#!/bin/sh
# install-antix-nvr.sh - rebuild this NVR node on antiX (runit) from scratch
#
#   sudo sh install-antix-nvr.sh --user axioo --iface enp0s4 \
#        [--cam-id 74544845 --cam-pass SECRET --cam-ip 192.168.1.102]
#
# Installs, in order: toolchain, ffmpeg, LightNVR (.deb), the detection stack
# (ncnn SSE2 + YOLO11n), four runit services, the multicast route, the loopback
# port guard and hidepid. Idempotent: safe to re-run.
#
# The camera arguments are optional; without them the decoder service is staged
# with placeholders and not enabled.
set -eu

NVR_USER=axioo
NVR_IFACE=enp0s4
CAM_ID=""
CAM_PASS=""
CAM_IP=""
CAM_USER=""

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '\n== %s\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --user)     NVR_USER=$2; shift 2 ;;
        --iface)    NVR_IFACE=$2; shift 2 ;;
        --cam-id)   CAM_ID=$2; shift 2 ;;
        --cam-pass) CAM_PASS=$2; shift 2 ;;
        --cam-ip)   CAM_IP=$2; shift 2 ;;
        --cam-user) CAM_USER=$2; shift 2 ;;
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
    nftables sqlite3 libsqlite3-dev 2>&1 | tail -2

log "2. LightNVR (latest trixie amd64 .deb)"
if command -v lightnvr >/dev/null 2>&1; then
    echo "   already installed: $(lightnvr --version 2>/dev/null | head -1)"
else
    REL=$(curl -s --max-time 20 https://api.github.com/repos/opensensor/lightNVR/releases/latest)
    URL=$(printf '%s' "$REL" | tr ',' '\n' | grep -o 'https://[^"]*trixie_amd64.deb' | head -1)
    [ -n "$URL" ] || die "could not find a trixie amd64 package in the latest release"
    echo "   $URL"
    curl -sSL -o /tmp/lightnvr.deb "$URL"
    apt-get install -y /tmp/lightnvr.deb 2>&1 | tail -2
fi

log "3. LightNVR configuration"
INI=/etc/lightnvr/lightnvr.ini
[ -f "$INI" ] || die "$INI missing"
LAN_IP=$(ip -4 -brief addr show "$NVR_IFACE" 2>/dev/null | awk '{print $3}' | cut -d/ -f1)
[ -n "$LAN_IP" ] || die "no IPv4 on $NVR_IFACE"
python3 - "$INI" "$LAN_IP" <<'PY'
import io, re, sys
ini, ip = sys.argv[1], sys.argv[2]
s = io.open(ini, encoding='utf-8').read()

def put(section, key, value):
    out, cur = [], None
    for line in s.splitlines():
        m = re.match(r'^\[(.+?)\]', line.strip())
        if m:
            cur = m.group(1)
        if cur == section and re.match(rf'^{re.escape(key)}\s*=', line):
            out.append(f'{key} = {value}')
            continue
        out.append(line)
    return "\n".join(out) + "\n"

s = put(s, 'web', 'port', '3000')
s = put(s, 'api_detection', 'url', 'http://localhost:9001/api/v1/detect')
s = put(s, 'api_detection', 'filter_classes', '')
s = put(s, 'go2rtc', 'external_ip', ip)
s = put(s, 'go2rtc', 'stun_enabled', 'false')
io.open(ini, 'w', encoding='utf-8').write(s)
print("   web port 3000, external_ip", ip, "stun off")
PY

log "4. detection stack"
OBJ="$NVR_HOME/objdet"
if [ ! -d "$OBJ/.git" ]; then
    git clone --depth 1 https://github.com/rughinnit/lightnvr-ncnn-detect.git "$OBJ"
    chown -R "$NVR_USER:$NVR_USER" "$OBJ"
fi
if [ ! -x "$OBJ/nanodet_worker" ]; then
    # newest ncnn release tag first; if the worker fails to build against it,
    # fall back to the commit this repo is known good with.
    TAG=$(curl -s --max-time 15 https://api.github.com/repos/Tencent/ncnn/releases/latest \
          | tr ',' '\n' | grep -o '"tag_name": *"[^"]*"' | cut -d'"' -f4 | head -1)
    echo "   building ncnn (tag: ${TAG:-pinned commit}) ??? this is the slow part"
    if [ -n "$TAG" ]; then
        if ! su -s /bin/sh -c "cd '$OBJ' && NCNN_COMMIT='$TAG' JOBS=2 ./build.sh" "$NVR_USER" 2>&1 | tail -3; then
            echo "   build failed against $TAG, falling back to the pinned commit"
            su -s /bin/sh -c "cd '$OBJ' && JOBS=2 ./build.sh" "$NVR_USER" 2>&1 | tail -3
        fi
    else
        su -s /bin/sh -c "cd '$OBJ' && JOBS=2 ./build.sh" "$NVR_USER" 2>&1 | tail -3
    fi
fi
su -s /bin/sh -c "cd '$OBJ' && ./fetch-models.sh" "$NVR_USER" 2>&1 | tail -2

log "5. runit services"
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
    }
}
EOF
cat > /etc/sv/portguard/run <<'EOF'
#!/bin/sh
exec 2>&1
/usr/sbin/nft delete table inet nvr_portguard 2>/dev/null || true
/usr/sbin/nft -f /etc/nftables/nvr-guard.nft
echo "port guard applied: 8999/8080 loopback only"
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
for i in 1 2 3 4 5 6 7 8 9 10; do
    /sbin/ip route replace 239.0.0.0/8 dev $NVR_IFACE 2>/dev/null && break
    sleep 3
done
exec sleep 86400
EOF

chmod 755 /etc/sv/lightnvr/run /etc/sv/lightnvr/log/run \
          /etc/sv/detectd/run /etc/sv/detectd/log/run \
          /etc/sv/portguard/run /etc/sv/portguard/log/run \
          /etc/sv/multicast-route/run

for s in lightnvr detectd portguard multicast-route; do
    [ -L "/etc/service/$s" ] || ln -s "/etc/sv/$s" "/etc/service/$s"
done

log "6. camera decoder"
if [ ! -x "$NVR_HOME/v380decoder/V380Decoder" ]; then
    VURL=$(curl -s --max-time 20 https://api.github.com/repos/PyanSofyan/V380Decoder/releases/latest \
           | tr ',' '\n' | grep -o 'https://[^"]*linux-x64.tar.gz' | head -1)
    if [ -n "$VURL" ]; then
        echo "   fetching $VURL"
        install -d "$NVR_HOME/v380decoder"
        curl -sSL -o /tmp/v380.tar.gz "$VURL"
        tar xzf /tmp/v380.tar.gz -C "$NVR_HOME/v380decoder"
        chmod +x "$NVR_HOME/v380decoder/V380Decoder"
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
cd $NVR_HOME/v380decoder
exec chpst -u $NVR_USER ./V380Decoder \\
    --id $CAM_ID \\
    --username ${CAM_USER:-$CAM_ID} \\
    --password $CAM_PASS \\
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

log "7. hidepid on /proc"
if ! grep -qE '^[[:space:]]*proc[[:space:]]+/proc[[:space:]]' /etc/fstab; then
    printf 'proc /proc proc defaults,hidepid=2 0 0\n' >> /etc/fstab
fi
mount -o remount,hidepid=2,nosuid,nodev,noexec /proc 2>/dev/null || true

log "8. starting"
sv up multicast-route 2>/dev/null || true
sv up portguard 2>/dev/null || true
sv up lightnvr 2>/dev/null || true
sv up detectd 2>/dev/null || true
[ -n "$CAM_ID" ] && sv up v380decoder 2>/dev/null || true
sleep 10

log "8b. creating the stream"
if [ -n "$CAM_ID" ] && [ -n "$CAM_PASS" ] && [ -n "$CAM_IP" ]; then
    sv down lightnvr 2>/dev/null || true
    sleep 2
    CAP_MB=$(df -m /var/lib/lightnvr | awk 'NR==2 {printf "%d", $2 * 0.7}')
    CAM_ID="$CAM_ID" CAM_PASS="$CAM_PASS" CAP_MB="$CAP_MB" python3 - <<'INNER'
import os, sqlite3, uuid
cid, cpw, cap = os.environ["CAM_ID"], os.environ["CAM_PASS"], int(os.environ["CAP_MB"])
db = "/var/lib/lightnvr/data/database/lightnvr.db"
url = f"rtsp://{cid}:{cpw}@127.0.0.1:8999/live"
con = sqlite3.connect(db); cur = con.cursor()
cur.execute("delete from streams where name='cctv'")
cur.execute("""insert into streams
  (name, url, enabled, streaming_enabled, width, height, fps, codec, priority,
   record, segment_duration, detection_based_recording, detection_model,
   detection_api_url, detection_threshold, detection_interval,
   pre_detection_buffer, post_detection_buffer, is_onvif, record_audio,
   retention_days, max_storage_mb, onvif_username, onvif_password, onvif_port,
   detection_object_filter, detection_object_filter_list, tags, camera_uuid)
  values ('cctv', ?, 1, 1, 1280, 720, 20, 'h264', 5,
          1, 30, 1, 'api-detection',
          'http://localhost:9001/api/v1/detect', 0.30, 1,
          10, 30, 1, 1,
          -1, ?, ?, ?, 8080,
          'none', '', 'cctv', ?)""",
          (url, cap, cid, cpw, str(uuid.uuid4())))
con.commit()
for row in cur.execute("select name, detection_model, detection_threshold, detection_interval, max_storage_mb from streams"):
    print("   ", row)
con.close()
INNER
    sv up lightnvr
    sleep 12
fi

log "9. verification"
sv status lightnvr detectd portguard multicast-route 2>&1 | sed 's/^/   /'
echo -n "   detector: "; curl -s --max-time 5 http://127.0.0.1:9001/health || echo "no response"; echo
echo "   web UI:   $(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:3000/)"
/sbin/ip route show 239.0.0.0/8 2>/dev/null | sed 's/^/   multicast: /'
echo "   detection cycles logged: $(grep -c 'Running detection' /var/log/lightnvr/current 2>/dev/null)"
echo "   snapshot failures logged: $(grep -c 'Failed to fetch snapshot' /var/log/lightnvr/current 2>/dev/null)"

log "10. software stack in place"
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
     - change the admin password
     - add the camera stream
     - set detection_based_recording = 1 (0.50 will not run detection without it)
     - threshold 0.15-0.30, interval 1, filter none, retention -1, size cap as wanted
EOF

