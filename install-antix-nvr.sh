#!/bin/sh
# install-antix-nvr.sh - rebuild this NVR node on antiX (runit) from scratch
#
#   sudo sh install-antix-nvr.sh --user axioo --iface eth0 --lan-addr 192.168.1.100/24 \
#        [--gateway 192.168.1.1 --dns 192.168.1.1] \
#        [--detect-model "v380-cctv:416"] \
#        [--cam-id 74544845 --cam-pass SECRET --cam-ip 192.168.1.102] \
#        [--cam-mac 02:11:22:33:44:55]
#
# Installs, in order: toolchain, ffmpeg, LightNVR (.deb), the detection stack
# (ncnn SSE2 + NanoDet/NanoDet-Plus/YOLO11n), the camera interface, the runit
# services, the multicast route, the loopback port guard and hidepid. Idempotent:
# safe to re-run.
#
# The camera arguments are optional; without them the decoder service is staged
# with placeholders and not enabled.
#
# The camera interface is configured here rather than left to the base system:
# a fixed address, the camera subnet route, and a locally administered MAC.
# dhcpcd is told to ignore the interface, because it drops an interface that
# loses carrier and an IPv4LL fallback (169.254/16) leaves the camera
# unreachable. The MAC is not cosmetic either -- the V380 firmware blacklists a
# client that logged in badly too often, so a rebuilt host on the same NIC
# cannot log in until it presents a different address (docs/FINDINGS.md #9).
set -eu

NVR_USER=axioo
NVR_IFACE=eth0
CAM_ID=""
CAM_PASS=""
CAM_IP=""
CAM_USER=""
CAM_MAC=""
LAN_ADDR=192.168.1.100/24
GATEWAY=""
DNS=""
DETECT_MODEL="v380-cctv:416"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '\n== %s\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --user)     NVR_USER=$2; shift 2 ;;
        --iface)    NVR_IFACE=$2; shift 2 ;;
        --lan-addr) LAN_ADDR=$2; shift 2 ;;
        --gateway)  GATEWAY=$2; shift 2 ;;
        --dns)      DNS=$2; shift 2 ;;
        --detect-model) DETECT_MODEL=$2; shift 2 ;;
        --cam-id)   CAM_ID=$2; shift 2 ;;
        --cam-pass) CAM_PASS=$2; shift 2 ;;
        --cam-ip)   CAM_IP=$2; shift 2 ;;
        --cam-user) CAM_USER=$2; shift 2 ;;
        --cam-mac)  CAM_MAC=$2; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -d /etc/runit ] || die "this does not look like a runit host"
id "$NVR_USER" >/dev/null 2>&1 || die "no such user: $NVR_USER"
NVR_HOME=$(getent passwd "$NVR_USER" | cut -d: -f6)
[ -d "$NVR_HOME" ] || die "cannot resolve home for $NVR_USER"

export DEBIAN_FRONTEND=noninteractive

log "1. packages"
apt-get update -qq
apt-get install -y --no-install-recommends \
    build-essential cmake git ffmpeg curl ca-certificates \
    nftables sqlite3 libsqlite3-dev \
    python3 iproute2 procps tzdata 2>&1 | tail -2

log "2. LightNVR (newest trixie amd64 .deb)"
if command -v lightnvr >/dev/null 2>&1; then
    echo "   already installed: $(lightnvr --version 2>/dev/null | head -1)"
else
    # Newer releases can be sid-only. v0.52.0 requires FFmpeg 9 and
    # libavcodec63, which trixie (FFmpeg 7.1) does not provide, so scan recent
    # releases for the newest asset built for trixie instead of assuming the
    # latest release has one.
    URL=$(curl -fsSL --max-time 20 \
        'https://api.github.com/repos/opensensor/lightNVR/releases?per_page=10' \
        | python3 -c '
import json, sys
for rel in json.load(sys.stdin):
    if rel.get("prerelease") or rel.get("draft"):
        continue
    for asset in rel.get("assets", []):
        if asset.get("name", "").endswith("trixie_amd64.deb"):
            print(asset["browser_download_url"])
            raise SystemExit
' || true)
    [ -n "$URL" ] || die "could not find a trixie amd64 package in recent releases"
    echo "   $URL"
    curl -fsSL -o /tmp/lightnvr.deb "$URL"
    apt-get install -y -o Dpkg::Options::="--force-confold" /tmp/lightnvr.deb 2>&1 | tail -2
fi

log "3. camera interface"
# One owner for the camera link: MAC, address and the camera subnet route.
# dhcpcd must stay away from it. With noprefixroute the kernel adds no subnet
# route for a manually assigned address, and without that route 192.168.1.102
# is unreachable while ip addr still looks correct.
LAN_ADDR_IP=${LAN_ADDR%%/*}
LAN_ADDR_PREFIX=${LAN_ADDR#*/}
[ "$LAN_ADDR_PREFIX" = "$LAN_ADDR" ] && LAN_ADDR_PREFIX=24
CAM_SUBNET=$(printf '%s' "$LAN_ADDR_IP" | awk -F. '{printf "%s.%s.%s.0/24", $1, $2, $3}')

if [ -n "$CAM_MAC" ]; then
    CAM_MAC_VALUE=$CAM_MAC
elif [ -f /etc/sv/eth0-camera/run ]; then
    CAM_MAC_VALUE=$(sed -n 's/^MAC=//p' /etc/sv/eth0-camera/run | head -1)
fi
if [ -z "${CAM_MAC_VALUE:-}" ]; then
    # Deterministic and locally administered: 02: plus five bytes of the
    # machine id, so a reinstall on the same host keeps the same address.
    SEED=$(cat /sys/class/dmi/id/product_uuid 2>/dev/null || hostname)
    CAM_MAC_VALUE="02:$(printf '%s' "$SEED" | sha256sum | cut -c1-10 | sed 's/\(..\)/\1:/g; s/:$//')"
fi
echo "   $NVR_IFACE: $LAN_ADDR_IP/$LAN_ADDR_PREFIX, MAC $CAM_MAC_VALUE"

mkdir -p /etc/sv/eth0-camera
cat > /etc/sv/eth0-camera/run <<EOF
#!/bin/sh
# The camera's wired segment: one owner for MAC, address and routes.
#
# MAC: the V380 firmware blacklists a client that logged in badly too often
# (the previous install produced 12,134 failed logins). It then accepts TCP and
# closes the socket without a byte, which V380Decoder reports as
# "[AUTH] failed receive response" -- indistinguishable from a wrong password.
# A locally administered address logs in on the first attempt.
#
# Address: this segment's DHCP is unreliable and an IPv4LL fallback leaves the
# camera unreachable, so the address is fixed. No default route is added by
# default, so the internet path stays wherever it is configured (wlan0 on a
# repair setup, nowhere in an offline camera-only deployment). Setting GATEWAY
# installs a default route on this interface for a wired internet uplink.
#
# dhcpcd ignores this interface (denyinterfaces in /etc/dhcpcd.conf), which is
# why this service also owns the camera subnet route.
exec 2>&1

MAC=$CAM_MAC_VALUE
ADDR=$LAN_ADDR_IP
PREFIX=$LAN_ADDR_PREFIX
CAM_SUBNET=$CAM_SUBNET
GATEWAY=$GATEWAY

while [ ! -e /sys/class/net/$NVR_IFACE ]; do sleep 2; done
echo "eth0-camera: owning $NVR_IFACE (mac \$MAC, address \$ADDR/\$PREFIX)"

while :; do
    if [ "\$(cat /sys/class/net/$NVR_IFACE/address 2>/dev/null)" != "\$MAC" ]; then
        echo "eth0-camera: setting MAC to \$MAC"
        ip link set $NVR_IFACE down 2>/dev/null
        ip link set $NVR_IFACE address "\$MAC"
        sleep 1
    fi
    ip link set $NVR_IFACE up 2>/dev/null
    if ! ip -4 addr show $NVR_IFACE 2>/dev/null | grep -q "inet \$ADDR/\$PREFIX"; then
        echo "eth0-camera: assigning \$ADDR/\$PREFIX"
        ip addr flush dev $NVR_IFACE scope global 2>/dev/null
        ip addr add "\$ADDR/\$PREFIX" dev $NVR_IFACE 2>/dev/null
    fi
    ip route replace "\$CAM_SUBNET" dev $NVR_IFACE src "\$ADDR" 2>/dev/null
    ip route replace 239.0.0.0/8 dev $NVR_IFACE 2>/dev/null
    if [ -n "\$GATEWAY" ]; then
        ip route replace default via "\$GATEWAY" dev $NVR_IFACE 2>/dev/null
    fi
    sleep 20
done
EOF
chmod 755 /etc/sv/eth0-camera/run

if [ -f /etc/dhcpcd.conf ]; then
    cp -p /etc/dhcpcd.conf "/root/dhcpcd.conf.bak.$(date +%Y%m%d%H%M%S)"
    python3 - <<PY
import io, re
p = "/etc/dhcpcd.conf"
s = io.open(p, encoding="utf-8").read()
s = re.sub(r"(?ms)^interface $NVR_IFACE\n(?:[ \t]+.*\n)*", "", s)
if "denyinterfaces $NVR_IFACE" not in s:
    s = s.rstrip("\n") + "\n\ndenyinterfaces $NVR_IFACE\n"
if not re.search(r"(?m)^noipv4ll\s*$", s):
    s = s.rstrip("\n") + "\nnoipv4ll\n"
io.open(p, "w", encoding="utf-8").write(s)
PY
    echo "   dhcpcd: denyinterfaces $NVR_IFACE, noipv4ll"
fi

if [ -n "$DNS" ]; then
    printf 'nameserver %s\n' "$DNS" > /etc/resolv.conf.head
    chmod 644 /etc/resolv.conf.head
    if ! grep -q '^nameserver' /etc/resolv.conf 2>/dev/null; then
        printf 'nameserver %s\n' "$DNS" >> /etc/resolv.conf
    fi
    echo "   DNS: /etc/resolv.conf.head contains nameserver $DNS"
fi

[ -L /etc/service/eth0-camera ] || ln -s /etc/sv/eth0-camera /etc/service/eth0-camera
sv up eth0-camera 2>/dev/null || true
sleep 5
ip -4 -brief addr show "$NVR_IFACE" 2>/dev/null | sed 's/^/   /'
ip route show "$CAM_SUBNET" 2>/dev/null | sed 's/^/   /'
echo "   MAC now: $(cat /sys/class/net/$NVR_IFACE/address 2>/dev/null)"

log "4. LightNVR configuration"
INI=/etc/lightnvr/lightnvr.ini
[ -f "$INI" ] || die "$INI missing"
LAN_IP=$LAN_ADDR_IP
if [ -z "$LAN_IP" ]; then
    LAN_IP=$(ip -4 -brief addr show "$NVR_IFACE" 2>/dev/null | awk '{print $3}' | cut -d/ -f1)
fi
if [ -z "$LAN_IP" ]; then
    echo "   no IPv4 on $NVR_IFACE yet; go2rtc external_ip set to loopback for now"
    echo "   re-run this installer once the camera cable is in to correct it"
    LAN_IP=127.0.0.1
fi
python3 - "$INI" "$LAN_IP" <<'PY'
import io, re, sys
ini, ip = sys.argv[1], sys.argv[2]
s = io.open(ini, encoding='utf-8').read()

def put(s, section, key, value):
    out, cur, done = [], None, False
    for line in s.splitlines():
        m = re.match(r'^\[(.+?)\]', line.strip())
        if m:
            if cur == section and not done:
                out.append(f'{key} = {value}')
                done = True
            cur = m.group(1)
        if cur == section and re.match(rf'^\s*;?\s*{re.escape(key)}\s*=', line):
            if not done:
                out.append(f'{key} = {value}')
                done = True
            continue
        out.append(line)
    if cur == section and not done:
        out.append(f'{key} = {value}')
        done = True
    if not done:
        out += ['', f'[{section}]', f'{key} = {value}']
    return "\n".join(out) + "\n"

s = put(s, 'web', 'port', '3000')
s = put(s, 'api_detection', 'url', 'http://localhost:9001/api/v1/detect')
s = put(s, 'api_detection', 'filter_classes', '')
s = put(s, 'detection', 'playback_limit', '0')
s = put(s, 'go2rtc', 'external_ip', ip)
s = put(s, 'go2rtc', 'stun_enabled', 'false')
io.open(ini, 'w', encoding='utf-8').write(s)
print("   web port 3000, playback_limit 0, external_ip", ip, "stun off")
PY

log "5. detection stack"
OBJ="$NVR_HOME/objdet"
if [ ! -d "$OBJ/.git" ]; then
    git clone --depth 1 https://github.com/rughinnit/lightnvr-ncnn-detect.git "$OBJ"
    chown -R "$NVR_USER:$NVR_USER" "$OBJ"
fi
if [ ! -x "$OBJ/nanodet_worker" ]; then
    # master head first; ncnn release tags lag the pin in this repo, so a tag
    # would be a downgrade. Fall back to the pinned commit if the worker does
    # not compile against current master.
    echo "   building ncnn (master) ??? this is the slow part"
    if ! su -s /bin/sh -c "cd '$OBJ' && NCNN_COMMIT=master JOBS=2 ./build.sh" "$NVR_USER" 2>&1 | tail -3; then
        echo "   master build failed, falling back to the pinned commit"
        su -s /bin/sh -c "cd '$OBJ' && JOBS=2 ./build.sh" "$NVR_USER" 2>&1 | tail -3
    fi
fi
su -s /bin/sh -c "cd '$OBJ' && ./fetch-models.sh" "$NVR_USER" 2>&1 | tail -2

log "6. runit services"
mkdir -p /var/log/lightnvr /var/log/detectd /var/log/portguard /var/log/v380decoder
mkdir -p /etc/sv/lightnvr/log /etc/sv/detectd/log /etc/sv/portguard/log /etc/sv/multicast-route

cat > /etc/sv/lightnvr/run <<EOF
#!/bin/sh
exec 2>&1
exec /usr/bin/lightnvr -c /etc/lightnvr/lightnvr.ini
EOF
cat > /etc/sv/lightnvr/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/lightnvr
EOF

cat > /etc/sv/detectd/run <<EOF
#!/bin/sh
exec 2>&1
cd $OBJ
# Fine-tuned 11-class (car, potted plant, motorcycle, person, fence, truck, bus,
# bicycle, dog, cat, bird) YOLO11n model "v380-cctv" for this camera, exported
# to ncnn at 416x256. No class filter.
# GOMP_SPINCOUNT=0 stops idle OpenMP threads from busy-spinning on two cores.
export GOMP_SPINCOUNT=0
export DETECTD_MODEL=$DETECT_MODEL
exec chpst -u $NVR_USER /usr/bin/python3 detectd.py
EOF
cat > /etc/sv/detectd/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/detectd
EOF

install -d -m 755 /etc/nftables
cat > /etc/nftables/nvr-guard.nft <<'EOF'
table inet nvr_portguard {
    chain input {
        type filter hook input priority 0; policy accept;
        iifname != "lo" tcp dport { 8999, 8080 } drop
        iifname != "lo" udp dport { 3702 } drop
    }
}
EOF
cat > /etc/sv/portguard/run <<'EOF'
#!/bin/sh
exec 2>&1
/usr/sbin/nft delete table inet nvr_portguard 2>/dev/null || true
/usr/sbin/nft -f /etc/nftables/nvr-guard.nft
echo "port guard applied: 8999/8080 tcp and 3702 udp loopback only"
exec sleep 86400
EOF
cat > /etc/sv/portguard/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/portguard
EOF

cat > /etc/sv/multicast-route/run <<EOF
#!/bin/sh
# ONVIF multicast must follow the camera interface: V380Decoder aborts in a
# loop when JoinMulticastGroup has no route, which happens whenever WiFi, the
# default route, is down.
exec 2>&1
while true; do
    /sbin/ip route replace 239.0.0.0/8 dev $NVR_IFACE 2>/dev/null || true
    sleep 30
done
EOF

chmod 755 /etc/sv/lightnvr/run /etc/sv/lightnvr/log/run \
          /etc/sv/detectd/run /etc/sv/detectd/log/run \
          /etc/sv/portguard/run /etc/sv/portguard/log/run \
          /etc/sv/multicast-route/run /etc/sv/eth0-camera/run

for s in eth0-camera lightnvr detectd portguard multicast-route; do
    [ -L "/etc/service/$s" ] || ln -s "/etc/sv/$s" "/etc/service/$s"
done

log "7. camera decoder"
if [ ! -x "$NVR_HOME/v380decoder/V380Decoder" ]; then
    VURL=$(curl -s --max-time 20 https://api.github.com/repos/PyanSofyan/V380Decoder/releases/latest \
           | tr ',' '\n' | grep -o 'https://[^"]*linux-x64.tar.gz' | head -1)
    if [ -n "$VURL" ]; then
        echo "   fetching $VURL"
        install -d "$NVR_HOME/v380decoder"
        curl -fsSL -o /tmp/v380.tar.gz "$VURL"
        curl -fsSL -o /tmp/v380.tar.gz.sha256 "$VURL.sha256"
        V380_SHA=$(awk '{print $1}' /tmp/v380.tar.gz.sha256)
        printf '%s  %s\n' "$V380_SHA" /tmp/v380.tar.gz | sha256sum -c -
        tar xzf /tmp/v380.tar.gz -C "$NVR_HOME/v380decoder"
        chmod +x "$NVR_HOME/v380decoder/V380Decoder"
        [ -f "$NVR_HOME/v380decoder/ffmpeg" ] && chmod +x "$NVR_HOME/v380decoder/ffmpeg"
        chown -R "$NVR_USER:$NVR_USER" "$NVR_HOME/v380decoder"
    else
        echo "   could not resolve a V380Decoder release; place the binary in $NVR_HOME/v380decoder"
    fi
fi
if [ -n "$CAM_ID" ] && [ -n "$CAM_PASS" ] && [ -n "$CAM_IP" ]; then
    install -d -m 700 /etc/v380decoder
    printf 'V380_PASSWORD=%s\n' "$CAM_PASS" > /etc/v380decoder/v380.env
    chmod 600 /etc/v380decoder/v380.env

    mkdir -p /etc/sv/v380decoder/log
    cat > /etc/sv/v380decoder/run <<EOF
#!/bin/sh
exec 2>&1
# The camera only answers the MAC pinned in /etc/sv/eth0-camera. Starting
# against the original NIC address looks like a wrong password and loops
# forever, so wait for the address to be in place first.
while [ "\$(cat /sys/class/net/$NVR_IFACE/address 2>/dev/null)" != "$CAM_MAC_VALUE" ]; do sleep 1; done
set -a
. /etc/v380decoder/v380.env
set +a
cd $NVR_HOME/v380decoder
PATH=$NVR_HOME/v380decoder:\$PATH
export PATH
exec chpst -u $NVR_USER ./V380Decoder \\
    --id $CAM_ID \\
    --username ${CAM_USER:-$CAM_ID} \\
    --password "\$V380_PASSWORD" \\
    --ip $CAM_IP \\
    --secure --enable-onvif --enable-api \\
    --output rtsp --rtsp-port 8999
EOF
    cat > /etc/sv/v380decoder/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/v380decoder
EOF
    chmod 755 /etc/sv/v380decoder/run /etc/sv/v380decoder/log/run
    [ -L /etc/service/v380decoder ] || ln -s /etc/sv/v380decoder /etc/service/v380decoder
    echo "   decoder enabled for $CAM_ID @ $CAM_IP"
else
    echo "   no camera arguments: decoder not configured"
fi

log "8. hidepid on /proc"
if ! grep -qE '^[[:space:]]*proc[[:space:]]+/proc[[:space:]]' /etc/fstab; then
    printf 'proc /proc proc defaults,hidepid=2 0 0\n' >> /etc/fstab
fi
mount -o remount,hidepid=2,nosuid,nodev,noexec /proc 2>/dev/null || true

log "8b. boot menu"
# This node is an appliance: one OS on the disk, no reason to sit at a menu.
# The config is edited rather than replaced so the antiX init-diversity
# conditionals above stay intact; the appended block wins because it is last.
if [ -f /etc/default/grub ] && command -v grub-mkconfig >/dev/null 2>&1; then
    cp -p /etc/default/grub "/root/grub.default.bak.$(date +%Y%m%d%H%M%S)"
    python3 - <<'PY'
import io, re
p = "/etc/default/grub"
s = io.open(p, encoding="utf-8").read()

def setkey(text, key, value):
    pat = re.compile(r"(?m)^\s*%s\s*=.*$" % re.escape(key))
    return pat.sub("%s=%s" % (key, value), text, count=1) if pat.search(text) else text

s = setkey(s, "GRUB_TIMEOUT", "0")
s = setkey(s, "GRUB_RECORDFAIL_TIMEOUT", "0")
s = setkey(s, "GRUB_DISABLE_OS_PROBER", "true")
if "Boot straight into antiX" not in s:
    s = s.rstrip("\n") + """
# Boot straight into antiX. No menu, no countdown: only one OS is installed.
# Hold Shift (BIOS) during boot to get the menu back if it is ever needed.
GRUB_TIMEOUT=0
GRUB_TIMEOUT_STYLE=hidden
GRUB_RECORDFAIL_TIMEOUT=0
GRUB_DISABLE_OS_PROBER=true
"""
io.open(p, "w", encoding="utf-8").write(s)
PY
    grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 || true
    echo "   timeout=0, timeout_style=hidden, recordfail=0, os-prober off"
    grep -E "^[[:space:]]*set timeout" /boot/grub/grub.cfg 2>/dev/null | sed 's/^/   /'
fi

log "9. starting"
sv up eth0-camera 2>/dev/null || true
i=0
while [ $i -lt 20 ]; do
    ip -4 -brief addr show "$NVR_IFACE" 2>/dev/null | grep -q "inet $LAN_ADDR_IP/" && break
    sleep 1
    i=$((i + 1))
done
sv up multicast-route 2>/dev/null || true
sv up portguard 2>/dev/null || true
sv up lightnvr 2>/dev/null || true
sv up detectd 2>/dev/null || true
[ -n "$CAM_ID" ] && sv up v380decoder 2>/dev/null || true
sleep 10

log "9b. creating the stream"
if [ -n "$CAM_ID" ] && [ -n "$CAM_PASS" ] && [ -n "$CAM_IP" ]; then
    sv down lightnvr 2>/dev/null || true
    sleep 2
    CAP_MB=$(df -m /var/lib/lightnvr | awk 'NR==2 {printf "%d", $2 * 0.85}')
    CAM_ID="$CAM_ID" CAM_PASS="$CAM_PASS" CAP_MB="$CAP_MB" python3 - <<'INNER'
import os, sqlite3, uuid
cid, cpw, cap = os.environ["CAM_ID"], os.environ["CAM_PASS"], int(os.environ["CAP_MB"])
db = "/var/lib/lightnvr/data/database/lightnvr.db"
url = f"rtsp://{cid}:{cpw}@127.0.0.1:8999/live"
api = "http://localhost:9001/api/v1/detect"
# Feed the recorder AAC instead of the camera's G.711. LightNVR transcodes PCM
# to AAC with FAAC, and that encoder returns AVERROR_EOF while draining at the
# end of a segment, which aborts the segment and leaves an unplayable MP4 with
# no moov atom. With AAC upstream the recorder copies the audio and that path
# never runs. Video is copied, not re-encoded.
override = f"ffmpeg:rtsp://{cid}:{cpw}@127.0.0.1:8999/live#video=copy#audio=aac"
# Dedicated detection stream. Without it detection runs on the main stream and
# only on keyframes (every ~2.5-3 s here). With detection_url set, LightNVR's
# detection thread decodes this second consumer continuously and samples every
# detection_interval (1 s, the minimum) -- measured flat 1.0 s at +0.1 load.
det_url = "rtsp://127.0.0.1:8554/cctv"
con = sqlite3.connect(db); cur = con.cursor()

# Never delete the row. Deleting resets everything the operator configured in
# the UI -- PTZ, detection zones, storage policy, ePTZ, tags -- and the ONVIF
# trigger also unclaims the camera in the discovery inventory. Update the
# fields this installer owns and leave the rest alone.
exists = cur.execute("select 1 from streams where name='cctv'").fetchone()
if exists:
    cur.execute("""update streams set
             url=?, enabled=1, streaming_enabled=1,
             detection_based_recording=1, detection_model='api-detection',
             detection_api_url=?, detection_threshold=0.25, detection_interval=1,
             detection_url=?,
             pre_detection_buffer=10, post_detection_buffer=30,
             is_onvif=1, onvif_username=?, onvif_password=?, onvif_port=8080,
             ptz_enabled=1, go2rtc_source_override=?
           where name='cctv'""", (url, api, det_url, cid, cpw, override))
    print("   stream exists: updated in place (UI state preserved)")
else:
    cur.execute("""insert into streams
      (name, url, enabled, streaming_enabled, width, height, fps, codec, priority,
       record, segment_duration, detection_based_recording, detection_model,
       detection_api_url, detection_threshold, detection_interval, detection_url,
       pre_detection_buffer, post_detection_buffer, is_onvif, record_audio,
       retention_days, max_storage_mb, onvif_username, onvif_password, onvif_port,
       detection_object_filter, detection_object_filter_list, tags, camera_uuid,
       ptz_enabled, go2rtc_source_override)
      values ('cctv', ?, 1, 1, 1280, 720, 20, 'h264', 5,
              1, 30, 1, 'api-detection',
              ?, 0.25, 1, ?,
              10, 30, 1, 1,
              -1, ?, ?, ?, 8080,
              'none', '', 'cctv', ?,
              1, ?)""",
              (url, api, det_url, cap, cid, cpw, str(uuid.uuid4()), override))
    print("   stream created")

con.commit()
for row in cur.execute("select name, detection_model, detection_threshold, detection_interval, "
                       "max_storage_mb, ptz_enabled from streams"):
    print("   ", row)
con.close()
INNER
    sv up lightnvr
    sleep 12
fi

log "10. verification"
sv status eth0-camera lightnvr detectd portguard multicast-route 2>&1 | sed 's/^/   /'
echo -n "   detector: "; curl -s --max-time 5 http://127.0.0.1:9001/health || echo "no response"; echo
echo "   model:    $DETECT_MODEL (DETECTD_MODEL in /etc/sv/detectd/run)"
echo "   web UI:   $(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:3000/)"
/sbin/ip route show 239.0.0.0/8 2>/dev/null | sed 's/^/   multicast: /'
echo "   camera link: $(ip -4 -brief addr show "$NVR_IFACE" 2>/dev/null | awk '{print $2, $3}') MAC $(cat /sys/class/net/$NVR_IFACE/address 2>/dev/null)"
echo "   APIPA addresses: $(ip -4 -brief addr show "$NVR_IFACE" 2>/dev/null | grep -c '169\.254' || true)"
echo "   default route: $(ip route show default 2>/dev/null | head -1)"
echo "   detection cycles logged: $(grep -c 'Running detection' /var/log/lightnvr/current 2>/dev/null)"
echo "   snapshot failures logged: $(grep -c 'Failed to fetch snapshot' /var/log/lightnvr/current 2>/dev/null)"
echo "   stream row: $(sqlite3 /var/lib/lightnvr/data/database/lightnvr.db \
    "select 'detection='||detection_based_recording||' threshold='||detection_threshold||' ptz='||ptz_enabled from streams where name='cctv';" 2>/dev/null)"

log "11. software stack in place"
echo "   LightNVR:   $(lightnvr --version 2>/dev/null | head -1)"
echo "   ffmpeg:     $(ffmpeg -version 2>/dev/null | head -1 | cut -d' ' -f1-3)"
echo "   ncnn:       $(git -C "$OBJ/ncnn" rev-parse --short HEAD 2>/dev/null) $(git -C "$OBJ/ncnn" describe --tags --always 2>/dev/null)"
echo "   compiler:   $(gcc --version 2>/dev/null | head -1)"
echo "   python:     $(python3 -V 2>&1)"
echo "   worker:     $(ls -l "$OBJ/nanodet_worker" 2>/dev/null | awk '{print $5 " bytes, " $6 " " $7}')"
echo "   models:     $(ls "$OBJ/models" 2>/dev/null | tr '\n' ' ')"
echo "   V380Decoder: $(ls -l "$NVR_HOME/v380decoder/V380Decoder" 2>/dev/null | awk '{print $5 " bytes"}')"

log "done"
cat <<EOF
   Next, in the LightNVR UI (http://$LAN_IP:3000):
     - change the admin password if this is a fresh install
EOF
if [ -n "$CAM_ID" ]; then
cat <<EOF
     - the cctv stream is already defined: detection on, PTZ enabled, retention off
     - threshold 0.25 (the stream API takes percent: PUT 25 stores 0.25), interval 1, filter none
EOF
else
cat <<EOF
     - add the camera stream (this run had no camera arguments)
     - set detection_based_recording = 1 (0.50 will not run detection without it)
EOF
fi
cat <<EOF

   The node uses the camera interface $NVR_IFACE at $LAN_ADDR_IP/$LAN_ADDR_PREFIX
   with MAC $CAM_MAC_VALUE. The UI is reachable from the camera LAN at
   http://$LAN_ADDR_IP:3000.
EOF
if [ -n "$GATEWAY" ]; then
    echo "   Default route: via $GATEWAY on $NVR_IFACE (internet), DNS ${DNS:-not set}."
else
    echo "   Default route: none (camera-LAN-only deployment), DNS ${DNS:-not set}."
fi
cat <<EOF
   ONVIF multicast stays pinned to $NVR_IFACE by 239.0.0.0/8.
EOF

