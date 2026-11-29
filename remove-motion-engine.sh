#!/bin/sh
# remove-motion-engine.sh
#
# Removes the motion engine added earlier and the inert motion_settings row,
# leaving only the api engine (our HTTP detector). Object detection should
# return to its pre-motion cadence of about 2.4 s.
#
#   sudo sh /home/axioo/objdet/remove-motion-engine.sh
set -eu

DB=/var/lib/lightnvr/data/database/lightnvr.db
STREAM=porch
TS=$(date +%Y%m%d%H%M%S)

printf 'remove-motion-engine.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"

echo "1. backup -> /root/lightnvr.db.bak9.$TS"
python3 - "$DB" "/root/lightnvr.db.bak9.$TS" <<'PY'
import sqlite3, sys
s = sqlite3.connect(sys.argv[1]); d = sqlite3.connect(sys.argv[2])
s.backup(d); d.close(); s.close()
PY

echo "2. engines before"
python3 - "$DB" "$STREAM" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
for r in con.execute("""select e.engine_key, e.engine_type, e.model_path, e.enabled
                        from stream_detection_engines e join streams s on s.id=e.stream_id
                        where s.name=? order by e.sort_order""", (sys.argv[2],)):
    print("   ", r)
con.close()
PY

echo "3. removing"
systemctl stop lightnvr || die "could not stop lightnvr"
python3 - "$DB" "$STREAM" <<'PY'
import sqlite3, sys
db, stream = sys.argv[1], sys.argv[2]
con = sqlite3.connect(db); cur = con.cursor()
sid = cur.execute("select id from streams where name=?", (stream,)).fetchone()
if not sid:
    raise SystemExit("no such stream")
sid = sid[0]
cur.execute("delete from stream_detection_engines where stream_id=? and engine_type='motion'", (sid,))
cur.execute("delete from motion_settings where stream_name=?", (stream,))
con.commit()
print("   motion engine rows removed:", cur.rowcount)
for r in cur.execute("""select engine_key, engine_type, model_path, enabled
                        from stream_detection_engines where stream_id=? order by sort_order""", (sid,)):
    print("   remaining:", r)
con.close()
PY
systemctl start lightnvr || die "lightnvr failed to start"

echo "4. observing 40 seconds"
sleep 40
echo "   motion log lines since restart: $(journalctl -u lightnvr --since '-45 seconds' --no-pager 2>/dev/null | grep -c 'Motion detected' || true)"
echo "   object detection cycles: $(journalctl -u lightnvr --since '-45 seconds' --no-pager 2>/dev/null | grep -c 'Running detection' || true)"
journalctl -u lightnvr --since '-45 seconds' --no-pager 2>/dev/null | grep "Running detection" | tail -6 \
  | sed 's/.*\[\([0-9-]*\) \([0-9:.]*\)\].*/   \2/'

echo
echo "done: only the api engine remains"
echo "to re-add motion later, run: sudo sh /home/axioo/objdet/enable-motion-engine.sh"

