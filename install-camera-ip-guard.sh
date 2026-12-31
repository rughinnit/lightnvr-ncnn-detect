#!/bin/sh
# install-camera-ip-guard.sh - keep the V360 decoder and LightNVR pointed at
# the two cameras when the router's DHCP pool swaps their addresses.
#
# The router has no DHCP reservation/static-IP option. This guard maps each
# camera by MAC from the kernel neighbour table and, after two consecutive
# matching observations, rewrites:
#   - /etc/v360-rtsp/v360_rtsp.json camera_ip (restarts v360-rtsp)
#   - LightNVR stream cctv url/sub_stream_url host (restarts lightnvr)
# Only the two camera MACs are tracked; unknown devices are ignored.
#
#   sudo sh install-camera-ip-guard.sh
set -eu

CONF=/etc/camera-ip-guard.conf
GUARD=/usr/local/sbin/camera-ip-guard.sh
V360_MAC=8c:bd:37:8a:9b:89
TOSHIBA_MAC=38:2a:8c:3f:ab:cb
NVR_USER=toshiba
STREAM=cctv

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -f /etc/lightnvr/lightnvr.ini ] || die "LightNVR not found"
[ -f /etc/v360-rtsp/v360_rtsp.json ] || die "v360 decoder config not found"
id "$NVR_USER" >/dev/null 2>&1 || die "no such user: $NVR_USER"

TS=$(date +%Y%m%d%H%M%S)
BK=/root/camera-ip-guard-install-$TS
mkdir -p "$BK"
if [ -d /etc/sv/camera-ip-guard ]; then cp -a /etc/sv/camera-ip-guard "$BK/sv-camera-ip-guard"; fi
if [ -f "$GUARD" ]; then cp -a "$GUARD" "$BK/camera-ip-guard.sh"; fi

cat > "$CONF" <<EOF
MAC_V360=$V360_MAC
MAC_TOSHIBA=$TOSHIBA_MAC
NVR_USER=$NVR_USER
STREAM=$STREAM
DB=/var/lib/lightnvr/data/database/lightnvr.db
V360_CONFIG=/etc/v360-rtsp/v360_rtsp.json
EOF
chmod 644 "$CONF"

cat > "$GUARD" <<'EOF'
#!/bin/sh
set -u
. /etc/camera-ip-guard.conf
TS=$(date +%Y%m%d%H%M%S)
PENDING=/run/camera-ip-guard.pending
COUNT=/run/camera-ip-guard.count
log() { echo "$(date '+%F %T') $*"; }

# Return the live IP for a MAC, preferring an active neighbour state over STALE.
# `ip neigh show dev eth0` prints: IP lladdr MAC STATE.
neigh_ip() {
    mac=$1
    ip=$(ip neigh show dev eth0 2>/dev/null | awk -v m="$mac" '
        $2 == "lladdr" && tolower($3) == tolower(m) && ($4 == "REACHABLE" || $4 == "DELAY" || $4 == "PROBE" || $4 == "PERMANENT") { print $1; exit }')
    [ -n "$ip" ] || ip=$(ip neigh show dev eth0 2>/dev/null | awk -v m="$mac" '
        $2 == "lladdr" && tolower($3) == tolower(m) && $4 != "FAILED" && $4 != "INCOMPLETE" { print $1; exit }')
    printf '%s\n' "$ip"
}

# Refresh the neighbour table when a camera MAC is missing from it.
sweep() {
    start=1
    while [ "$start" -le 254 ]; do
        end=$((start + 31)); [ "$end" -gt 254 ] && end=254
        i=$start
        while [ "$i" -le "$end" ]; do
            ping -c1 -W1 "192.168.1.$i" >/dev/null 2>&1 &
            i=$((i + 1))
        done
        wait
        start=$((end + 1))
    done
}

config_v360_ip() {
    python3 - "$V360_CONFIG" <<'PY'
import json, sys
try:
    print(json.load(open(sys.argv[1])).get('camera_ip', ''))
except Exception:
    print('')
PY
}

config_toshiba_ip() {
    python3 - "$DB" "$STREAM" <<'PY'
import sqlite3, sys, re
try:
    con = sqlite3.connect(sys.argv[1])
    row = con.execute("select url from streams where name=?", (sys.argv[2],)).fetchone()
    con.close()
    if row and row[0]:
        m = re.match(r'^rtsp://([^/:]+)', row[0])
        print(m.group(1) if m else '')
    else:
        print('')
except Exception:
    print('')
PY
}

update_v360() {
    new_ip=$1
    log "updating v360 decoder camera_ip $2 -> $new_ip"
    cp -a "$V360_CONFIG" "/root/camera-ip-guard-$TS-v360_rtsp.json" 2>/dev/null || true
    python3 - "$V360_CONFIG" "$new_ip" <<'PY'
import json, sys
p, ip = sys.argv[1], sys.argv[2]
d = json.load(open(p))
d['camera_ip'] = ip
with open(p, 'w', encoding='utf-8') as f:
    json.dump(d, f, indent=2)
    f.write('\n')
PY
    chown "$NVR_USER:$NVR_USER" "$V360_CONFIG"
    chmod 600 "$V360_CONFIG"
    sv restart /etc/service/v360-rtsp || true
}

update_toshiba() {
    new_ip=$1
    log "updating LightNVR $STREAM URL host $2 -> $new_ip"
    cp -a "$DB" "/root/camera-ip-guard-$TS-lightnvr.db" 2>/dev/null || true
    sv down /etc/service/lightnvr 2>/dev/null || true
    sleep 2
    python3 - "$DB" "$STREAM" "$new_ip" <<'PY'
import sqlite3, sys, re
db, stream, ip = sys.argv[1], sys.argv[2], sys.argv[3]
con = sqlite3.connect(db)
row = con.execute("select url, sub_stream_url from streams where name=?", (stream,)).fetchone()
if not row:
    raise SystemExit('stream missing: ' + stream)
def replace_host(url):
    if not url:
        return url
    return re.sub(r'^rtsp://[^/:]+', 'rtsp://' + ip, url)
new_url, new_sub = replace_host(row[0]), replace_host(row[1])
con.execute("update streams set url=?, sub_stream_url=? where name=?", (new_url, new_sub, stream))
con.commit()
print('stream', stream, 'url=', new_url, 'sub=', new_sub)
con.close()
PY
    sv up /etc/service/lightnvr 2>/dev/null || true
}

last_sweep=0
while true; do
    v360_ip=$(neigh_ip "$MAC_V360")
    toshiba_ip=$(neigh_ip "$MAC_TOSHIBA")
    now=$(date +%s)

    if [ -z "$v360_ip" ] || [ -z "$toshiba_ip" ] || [ "$v360_ip" = "$toshiba_ip" ]; then
        if [ $((now - last_sweep)) -ge 300 ]; then
            log "camera MAC missing or ambiguous (v360='${v360_ip:-?}' toshiba='${toshiba_ip:-?}'), refreshing neighbour table"
            sweep
            last_sweep=$(date +%s)
        fi
        rm -f "$PENDING" "$COUNT"
        sleep 15
        continue
    fi

    cfg_v360=$(config_v360_ip)
    cfg_toshiba=$(config_toshiba_ip)

    if [ "$v360_ip" != "$cfg_v360" ] || [ "$toshiba_ip" != "$cfg_toshiba" ]; then
        pending=$(cat "$PENDING" 2>/dev/null || true)
        if [ "$pending" = "$v360_ip $toshiba_ip" ]; then
            n=$(cat "$COUNT" 2>/dev/null || echo 0)
            n=$((n + 1))
        else
            printf '%s %s\n' "$v360_ip" "$toshiba_ip" > "$PENDING"
            n=1
        fi
        echo "$n" > "$COUNT"
        log "lease change observed: v360=$v360_ip (config $cfg_v360), toshiba=$toshiba_ip (config $cfg_toshiba) confirm $n/2"
        if [ "$n" -ge 2 ]; then
            if [ "$v360_ip" != "$cfg_v360" ]; then update_v360 "$v360_ip" "$cfg_v360"; fi
            if [ "$toshiba_ip" != "$cfg_toshiba" ]; then update_toshiba "$toshiba_ip" "$cfg_toshiba"; fi
            rm -f "$PENDING" "$COUNT"
        fi
    else
        rm -f "$PENDING" "$COUNT"
    fi

    sleep 15
done
EOF
chmod 755 "$GUARD"

mkdir -p /etc/sv/camera-ip-guard/log /var/log/camera-ip-guard
cat > /etc/sv/camera-ip-guard/run <<'EOF'
#!/bin/sh
exec 2>&1
exec /usr/local/sbin/camera-ip-guard.sh
EOF
chmod 755 /etc/sv/camera-ip-guard/run
cat > /etc/sv/camera-ip-guard/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/camera-ip-guard
EOF
chmod 755 /etc/sv/camera-ip-guard/log/run
if [ ! -e /etc/service/camera-ip-guard ]; then
    ln -s /etc/sv/camera-ip-guard /etc/service/camera-ip-guard
    sleep 6
fi
sv restart /etc/service/camera-ip-guard >/dev/null 2>&1 || true
sleep 2
sv status /etc/service/camera-ip-guard || true
tail -5 /var/log/camera-ip-guard/current 2>/dev/null || true
echo "installed: $GUARD, $CONF"
echo "backup: $BK"
