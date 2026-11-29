#!/bin/sh
# set-object-filter.sh - remove the per-stream class filter
#
#   sudo sh /home/axioo/objdet/set-object-filter.sh
#
# Clears detection_object_filter to "none" and empties the class list, so any
# class the model returns is stored and drawn: person, car, chair, whatever.
#
# Note: the parked car is detected on every cycle. With no filter that becomes a
# stored detection roughly every 2-3 seconds, so watch the database size and the
# event list for the first hour.
set -eu

DB=/var/lib/lightnvr/data/database/lightnvr.db
TS=$(date +%Y%m%d%H%M%S)

printf 'set-object-filter.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"

echo "1. backup"
python3 - "$DB" "/root/lightnvr.db.bak6.$TS" <<'PY'
import sqlite3, sys
s = sqlite3.connect(sys.argv[1]); d = sqlite3.connect(sys.argv[2])
s.backup(d); d.close(); s.close()
PY
echo "   -> /root/lightnvr.db.bak6.$TS"

echo "2. before"
python3 - "$DB" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
for name, f, lst in con.execute("select name, detection_object_filter, detection_object_filter_list from streams"):
    print(f"   {name}: filter={f!r} list={lst!r}")
for tbl in ("detections", "events"):
    try:
        print(f"   {tbl} rows: {con.execute(f'select count(*) from {tbl}').fetchone()[0]}")
    except Exception:
        pass
con.close()
PY
ls -l "$DB" | awk '{print "   db size: " $5 " bytes"}'

echo "3. clearing the filter"
systemctl stop lightnvr || die "could not stop lightnvr"
python3 - "$DB" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1]); cur = con.cursor()
for sid, name in cur.execute("select id, name from streams").fetchall():
    cur.execute("update streams set detection_object_filter='none', detection_object_filter_list='' where id=?", (sid,))
    print(f"   {name}: filter=none, list empty")
con.commit(); con.close()
PY
systemctl start lightnvr || die "lightnvr failed to start"
sleep 3

echo "4. after"
python3 - "$DB" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
for name, f, lst in con.execute("select name, detection_object_filter, detection_object_filter_list from streams"):
    print(f"   {name}: filter={f!r} list={lst!r}")
con.close()
PY

echo "5. state"
systemctl is-active lightnvr | sed 's/^/   lightnvr: /'
df -h / | tail -1 | sed 's/^/   /'

echo
echo "done: no class filter; every detected class is stored and drawn"
echo "rollback:"
echo "  sudo systemctl stop lightnvr"
echo "  sudo cp /root/lightnvr.db.bak6.$TS $DB && sudo rm -f $DB-wal $DB-shm"
echo "  sudo systemctl start lightnvr"

