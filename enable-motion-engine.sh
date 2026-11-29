#!/bin/sh
# enable-motion-engine.sh
#
# The motion_settings row alone does not attach motion: in this build the
# per-stream engine table decides. This adds a 'motion' engine beside the
# existing 'api' engine (the legacy-primary row) and then tests whether both
# actually run, because the upstream docs warn that HTTP api engines can be
# isolated when several engines are active.
#
#   sudo sh /home/axioo/objdet/enable-motion-engine.sh
set -eu

DB=/var/lib/lightnvr/data/database/lightnvr.db
STREAM=porch
TS=$(date +%Y%m%d%H%M%S)

printf 'enable-motion-engine.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"

echo "1. backup"
python3 - "$DB" "/root/lightnvr.db.bak8.$TS" <<'PY'
import sqlite3, sys
s = sqlite3.connect(sys.argv[1]); d = sqlite3.connect(sys.argv[2])
s.backup(d); d.close(); s.close()
PY
echo "   -> /root/lightnvr.db.bak8.$TS"

echo "2. engines before"
python3 - "$DB" "$STREAM" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
rows = con.execute("""select e.engine_key, e.engine_type, e.model_path, e.enabled, e.interval_seconds
                      from stream_detection_engines e join streams s on s.id=e.stream_id
                      where s.name=?""", (sys.argv[2],)).fetchall()
for r in rows: print("   ", r)
con.close()
PY

echo "3. adding the motion engine"
systemctl stop lightnvr || die "could not stop lightnvr"
python3 - "$DB" "$STREAM" <<'PY'
import sqlite3, sys
db, stream = sys.argv[1], sys.argv[2]
con = sqlite3.connect(db); cur = con.cursor()
sid = cur.execute("select id from streams where name=?", (stream,)).fetchone()
if not sid:
    raise SystemExit(f"no stream named {stream}")
sid = sid[0]
cur.execute("""insert into stream_detection_engines
               (stream_id, engine_key, engine_type, model_path, enabled, threshold,
                interval_seconds, sort_order, config_json)
               values (?, 'motion-builtin', 'motion', 'motion', 1, 0.5, 1, 10, '{}')
               on conflict(stream_id, engine_key) do update set
                 enabled=1, interval_seconds=1, updated_at=strftime('%s','now')""", (sid,))
con.commit()
print("   engine rows now:")
for r in con.execute("""select engine_key, engine_type, model_path, enabled, interval_seconds
                        from stream_detection_engines where stream_id=? order by sort_order""", (sid,)):
    print("   ", r)
con.close()
PY
systemctl start lightnvr || die "lightnvr failed to start"

echo "4. testing coexistence for 75 seconds"
sleep 75

MOTION=$(journalctl -u lightnvr --since '-90 seconds' --no-pager 2>/dev/null | grep -ciE "motion detection enabled for stream|configured motion detection for stream" || true)
CYCLES=$(journalctl -u lightnvr --since '-90 seconds' --no-pager 2>/dev/null | grep -c 'Running detection' || true)
echo "   motion attach lines: $MOTION"
echo "   object detection cycles: $CYCLES"
journalctl -u lightnvr --since '-90 seconds' --no-pager 2>/dev/null | grep -iE "motion" | tail -4 | sed 's/^.*\] /   /'

if [ "$CYCLES" -lt 10 ]; then
    echo
    echo "object detection stopped while motion was attached."
    echo "removing the motion engine so detection keeps working."
    systemctl stop lightnvr
    python3 - "$DB" "$STREAM" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1]); cur = con.cursor()
sid = cur.execute("select id from streams where name=?", (sys.argv[2],)).fetchone()[0]
cur.execute("delete from stream_detection_engines where stream_id=? and engine_key='motion-builtin'", (sid,))
con.commit(); con.close()
print("   motion engine removed")
PY
    systemctl start lightnvr
    sleep 3
    echo "they cannot run together in this build; object detection restored."
    exit 2
fi

echo
echo "done: motion engine attached and object detection still running"
echo "rollback:"
echo "  sudo systemctl stop lightnvr"
echo "  sudo cp /root/lightnvr.db.bak8.$TS $DB && sudo rm -f $DB-wal $DB-shm"
echo "  sudo systemctl start lightnvr"

