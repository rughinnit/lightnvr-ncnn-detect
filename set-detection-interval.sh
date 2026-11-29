#!/bin/sh
# set-detection-interval.sh <seconds>
#
#   sudo sh /home/axioo/objdet/set-detection-interval.sh 1
#
# LightNVR grabs one JPEG per interval and posts it to the detector. At 640 the
# inference costs roughly 0.7-1.0 s on this CPU, so 1 s is the fastest setting
# that can still keep up; lower is not supported (integer seconds, minimum 1).
set -eu

SECS=${1:-2}
DB=/var/lib/lightnvr/data/database/lightnvr.db
TS=$(date +%Y%m%d%H%M%S)

printf 'set-detection-interval.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"
case "$SECS" in
    ''|*[!0-9]*) die "interval must be a positive integer (seconds)" ;;
esac
[ "$SECS" -ge 1 ] || die "interval must be at least 1 second"

echo "1. backup"
python3 - "$DB" "/root/lightnvr.db.bak3.$TS" <<'PY'
import sqlite3, sys
s = sqlite3.connect(sys.argv[1]); d = sqlite3.connect(sys.argv[2])
s.backup(d); d.close(); s.close()
PY
echo "   -> /root/lightnvr.db.bak3.$TS"

rollback() {
    printf 'FAILED: %s\nrestoring\n' "$*" >&2
    systemctl stop lightnvr 2>/dev/null || true
    cp -p "/root/lightnvr.db.bak3.$TS" "$DB"
    rm -f "$DB-wal" "$DB-shm"
    systemctl start lightnvr
    sleep 3
    exit 1
}

echo "2. setting detection_interval=$SECS"
systemctl stop lightnvr || rollback "could not stop lightnvr"
python3 - "$DB" "$SECS" <<'PY'
import sqlite3, sys
db, secs = sys.argv[1], int(sys.argv[2])
con = sqlite3.connect(db)
cur = con.cursor()
for sid, name in cur.execute("select id, name from streams").fetchall():
    cur.execute("update streams set detection_interval=? where id=?", (secs, sid))
    print(f"   {name}: detection_interval={secs}")
con.commit(); con.close()
PY
systemctl start lightnvr || rollback "lightnvr failed to start"

echo "3. observing for 45 seconds"
START=$(date +%s)
sleep 45
END=$(date +%s)
WINDOW=$((END - START))

COUNT=$(journalctl -u detectd --since "@$START" --no-pager 2>/dev/null | grep -c "detections in" || true)
echo "   requests in ${WINDOW}s: $COUNT"
if [ "$COUNT" -gt 0 ]; then
    echo "   effective cadence: $(awk "BEGIN{printf \"%.2f\", $WINDOW/$COUNT}") s between frames"
    journalctl -u detectd --since "@$START" --no-pager 2>/dev/null \
        | grep -o "in [0-9]* ms" | awk '{gsub(" ms","",$2); s+=$2; n++} END{if(n)printf "   average inference: %.0f ms over %d frames\n", s/n, n}'
fi

if ! python3 - <<'PY'
import sys
n = 0
for path in ("/proc/net/tcp", "/proc/net/tcp6"):
    try:
        with open(path) as fh:
            next(fh)
            for line in fh:
                p = line.split()
                if len(p) > 3 and p[3] == "01" and int(p[2].split(":")[1], 16) == 8999:
                    n += 1
    except FileNotFoundError:
        pass
print(f"   recorder sessions: {n}")
sys.exit(0 if n else 1)
PY
then
    rollback "recorder is not connected"
fi

echo "   load: $(cut -d' ' -f1-3 /proc/loadavg)"
echo "   temp: $(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo n/a)"
echo "   new clips in the window: $(find /var/lib/lightnvr/data/recordings -name '*.mp4' -newermt "-${WINDOW} seconds" 2>/dev/null | wc -l)"

echo
echo "done: detection_interval=$SECS"
echo "rollback:"
echo "  sudo systemctl stop lightnvr"
echo "  sudo cp /root/lightnvr.db.bak3.$TS $DB && sudo rm -f $DB-wal $DB-shm"
echo "  sudo systemctl start lightnvr"

