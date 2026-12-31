#!/bin/sh
# Install two runit guards used by the antiX NVR nodes:
#
#   detect-annotate  Re-enter annotation-only detection 30 s after each
#                    LightNVR start. At boot the detection thread starts before
#                    the continuous recording writer is registered, so it
#                    creates a duplicate detection_* clip; a stream refresh
#                    restarts the thread once the writer is up.
#   record-watchdog  Restart LightNVR if the newest continuous segment has not
#                    been written for 180 s (at most once per 10 minutes).
#
# Both guards assume stream name cctv and recordings under
# /var/lib/lightnvr/data/recordings/mp4/cctv. The API key is read from
# /etc/lightnvr/detect-annotate.key (mode 600); if the file is missing, a key
# is issued for admin user 1 using the latest web session in the database.
set -eu

DB=/var/lib/lightnvr/data/database/lightnvr.db
KEY_FILE=/etc/lightnvr/detect-annotate.key
STREAM=cctv
REC_DIR=/var/lib/lightnvr/data/recordings/mp4/cctv

[ "$(id -u)" -eq 0 ] || { echo "error: run with sudo" >&2; exit 1; }
[ -f "$DB" ] || { echo "error: missing $DB" >&2; exit 1; }

TS=$(date +%Y%m%d%H%M%S)
BK=/root/detection-guards-$TS
mkdir -p "$BK"
for svc in detect-annotate record-watchdog; do
    if [ -d "/etc/sv/$svc" ]; then cp -a "/etc/sv/$svc" "$BK/$svc"; fi
done

# Ensure an API key exists. The refresh endpoint needs AUTHZ_CAMERA_CONFIGURE;
# admin user 1 with an API key satisfies it.
if [ ! -s "$KEY_FILE" ]; then
    python3 - "$DB" "$KEY_FILE" <<'PY'
import json, os, sqlite3, sys, urllib.request, urllib.error
db, keyfile = sys.argv[1], sys.argv[2]
con = sqlite3.connect(db)
row = con.execute("select token from sessions order by last_activity_at desc limit 1").fetchone()
con.close()
if not row or not row[0]:
    raise SystemExit("error: no web session in database; log in to the UI once or create the key file manually")
req = urllib.request.Request('http://127.0.0.1:3000/api/auth/users/1/api-key', data=b'{}', method='POST',
    headers={'Cookie': 'session=' + row[0], 'Content-Type': 'application/json'})
try:
    with urllib.request.urlopen(req, timeout=10) as r:
        data = json.loads(r.read())
except urllib.error.HTTPError as e:
    raise SystemExit(f"error: API key request failed: HTTP {e.code} {e.read()[:200]!r}")
key = data.get('api_key') or data.get('key')
if not key:
    raise SystemExit(f"error: unexpected API key response: {data}")
fd = os.open(keyfile, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, key.encode())
os.close(fd)
print('issued API key:', keyfile)
PY
else
    chmod 600 "$KEY_FILE"
    echo "using existing API key: $KEY_FILE"
fi

mkdir -p /etc/sv/detect-annotate /etc/sv/record-watchdog

cat > /etc/sv/detect-annotate/run <<'EOF'
#!/bin/sh
# Re-enter annotation-only detection 30 s after each LightNVR start for every
# enabled stream that records continuously and runs detection.
exec 2>&1
DB=/var/lib/lightnvr/data/database/lightnvr.db
KEY_FILE=/etc/lightnvr/detect-annotate.key
last=""
while true; do
    pid=$(sv status /etc/service/lightnvr 2>/dev/null | sed -n 's/.*lightnvr: (pid \([0-9][0-9]*\)).*/\1/p')
    if [ -n "$pid" ] && [ "$pid" != "$last" ]; then
        sleep 30
        pid2=$(sv status /etc/service/lightnvr 2>/dev/null | sed -n 's/.*lightnvr: (pid \([0-9][0-9]*\)).*/\1/p')
        if [ -n "$pid2" ] && [ "$pid2" = "$pid" ] && [ -s "$KEY_FILE" ] && [ -f "$DB" ]; then
            streams=$(sqlite3 "$DB" "select name from streams where enabled=1 and record=1 and detection_based_recording=1 order by name;" 2>/dev/null || true)
            for STREAM in $streams; do
                if curl -fsS --max-time 15 -X POST \
                    -H "X-API-Key: $(cat "$KEY_FILE")" \
                    "http://127.0.0.1:3000/api/streams/$STREAM/refresh" >/dev/null 2>&1; then
                    echo "$(date '+%F %T') refreshed $STREAM after lightnvr pid $pid start"
                else
                    echo "$(date '+%F %T') refresh failed for $STREAM (lightnvr pid $pid)"
                fi
            done
        fi
        last=$pid
    fi
    sleep 5
done
EOF
chmod 755 /etc/sv/detect-annotate/run

cat > /etc/sv/record-watchdog/run <<'EOF'
#!/bin/sh
# Restart LightNVR when a continuously recording stream has not written a
# segment for more than 180 s, at most once per 10 minutes.
exec 2>&1
DB=/var/lib/lightnvr/data/database/lightnvr.db
REC_ROOT=/var/lib/lightnvr/data/recordings/mp4
STAMP=/run/record-watchdog.last-restart
while true; do
    sleep 60
    streams=$(sqlite3 "$DB" "select name from streams where enabled=1 and record=1 order by name;" 2>/dev/null || true)
    [ -n "$streams" ] || continue
    now=$(date +%s)
    stale=""
    for STREAM in $streams; do
        newest=$(find "$REC_ROOT/$STREAM" -type f -name 'recording_*.mp4' -printf '%T@\n' 2>/dev/null | sort -n | tail -1)
        [ -n "$newest" ] || continue
        age=$(( now - ${newest%.*} ))
        if [ "$age" -gt 180 ]; then
            stale="$stale $STREAM:${age}s"
        fi
    done
    if [ -n "$stale" ]; then
        last=0
        [ -f "$STAMP" ] && last=$(cat "$STAMP" 2>/dev/null || echo 0)
        if [ $(( now - last )) -ge 600 ]; then
            echo "$(date '+%F %T') newest continuous segment stale:${stale}, restarting lightnvr"
            echo "$now" > "$STAMP"
            sv restart /etc/service/lightnvr
        fi
    fi
done
EOF
chmod 755 /etc/sv/record-watchdog/run

# Give both guards an svlogd logger. Without a log/run, runit forwards their
# stdout to the console, so refresh/restart notices print over the tty login
# prompt.
mkdir -p /etc/sv/detect-annotate/log /etc/sv/record-watchdog/log \
         /var/log/detect-annotate /var/log/record-watchdog
cat > /etc/sv/detect-annotate/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/detect-annotate
EOF
cat > /etc/sv/record-watchdog/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/record-watchdog
EOF
chmod 755 /etc/sv/detect-annotate/log/run /etc/sv/record-watchdog/log/run

for svc in detect-annotate record-watchdog; do
    if [ ! -e "/etc/service/$svc" ]; then
        ln -s "/etc/sv/$svc" "/etc/service/$svc"
    fi
done
# runsvdir notices the new symlinks on its own scan; wait briefly, then
# restart any existing guard processes so they load the freshly written run
# files (a shell reading a run file that is overwritten in place can stall).
sleep 3
sv restart /etc/service/detect-annotate >/dev/null 2>&1 || true
sv restart /etc/service/record-watchdog >/dev/null 2>&1 || true
sleep 1
# An already-running runsv does not adopt a log/ directory added after it
# started. Cycle the /etc/service symlink so runsvdir respawns it with the
# svlogd logger attached.
for svc in detect-annotate record-watchdog; do
    if [ -L "/etc/service/$svc" ] && [ ! -e "/etc/sv/$svc/log/supervise/ok" ]; then
        target=$(readlink "/etc/service/$svc")
        rm "/etc/service/$svc"
        sleep 6
        ln -s "$target" "/etc/service/$svc"
        sleep 6
    fi
done
sv status /etc/service/detect-annotate /etc/service/record-watchdog || true
echo "backup of previous service definitions (if any): $BK"
