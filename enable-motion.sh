#!/bin/sh
# enable-motion.sh
#
# Turns on LightNVR's own motion detection for the porch stream and verifies
# that the API object detection keeps running alongside it.
#
#   sudo sh /home/axioo/objdet/enable-motion.sh
set -eu

DB=/var/lib/lightnvr/data/database/lightnvr.db
STREAM=porch
TS=$(date +%Y%m%d%H%M%S)

printf 'enable-motion.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"

echo "0. what the interval floor actually is"
grep -rn "define DEFAULT_DETECTION_INTERVAL" /home/axioo/lightnvr/include /home/axioo/lightnvr/src 2>/dev/null | head -2 | sed 's/^/   /'

echo "1. backup"
python3 - "$DB" "/root/lightnvr.db.bak7.$TS" <<'PY'
import sqlite3, sys
s = sqlite3.connect(sys.argv[1]); d = sqlite3.connect(sys.argv[2])
s.backup(d); d.close(); s.close()
PY
echo "   -> /root/lightnvr.db.bak7.$TS"

echo "2. motion settings before"
python3 - "$DB" "$STREAM" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
rows = list(con.execute("select stream_name, enabled, sensitivity, threshold, cooldown_seconds, min_motion_frames from motion_settings where stream_name=?", (sys.argv[2],)))
print("   " + (str(rows) if rows else "no row for this stream"))
con.close()
PY

echo "3. enabling motion detection"
systemctl stop lightnvr || die "could not stop lightnvr"
python3 - "$DB" "$STREAM" <<'PY'
import sqlite3, sys
db, stream = sys.argv[1], sys.argv[2]
con = sqlite3.connect(db); cur = con.cursor()
cur.execute("""insert into motion_settings
               (stream_name, enabled, sensitivity, threshold, cooldown_seconds, min_motion_frames, updated_at)
               values (?,1,0.5,0.01,5,3,strftime('%s','now'))
               on conflict(stream_name) do update set
                 enabled=1, sensitivity=0.5, threshold=0.01,
                 cooldown_seconds=5, min_motion_frames=3,
                 updated_at=strftime('%s','now')""", (stream,))
con.commit(); con.close()
print("   motion_settings upserted for", stream)
PY
systemctl start lightnvr || die "lightnvr failed to start"

echo "4. motion settings after"
python3 - "$DB" "$STREAM" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
for row in con.execute("select stream_name, enabled, sensitivity, threshold, cooldown_seconds, min_motion_frames from motion_settings where stream_name=?", (sys.argv[2],)):
    print("   ", row)
con.close()
PY

echo "5. waiting 60 seconds to see both engines at work"
sleep 60

echo "   motion lines:"
journalctl -u lightnvr --since '-70 seconds' --no-pager 2>/dev/null | grep -iE "motion" | tail -5 | sed 's/^.*\] /   /'

echo "   object detection cycles: $(journalctl -u lightnvr --since '-70 seconds' --no-pager 2>/dev/null | grep -c 'Running detection')"

CYCLES=$(journalctl -u lightnvr --since '-70 seconds' --no-pager 2>/dev/null | grep -c 'Running detection' || true)
if [ "$CYCLES" -lt 5 ]; then
    echo "object detection stopped after enabling motion; rolling back" >&2
    systemctl stop lightnvr
    cp -p "/root/lightnvr.db.bak7.$TS" "$DB"
    rm -f "$DB-wal" "$DB-shm"
    systemctl start lightnvr
    sleep 3
    exit 1
fi

echo
echo "done: motion detection on, object detection still running"
echo "rollback:"
echo "  sudo systemctl stop lightnvr"
echo "  sudo cp /root/lightnvr.db.bak7.$TS $DB && sudo rm -f $DB-wal $DB-shm"
echo "  sudo systemctl start lightnvr"

