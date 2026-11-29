#!/bin/sh
# set-storage-policy.sh [GB]
#
# Drop the age-based retention (retention_days = -1) and enforce a size cap
# instead (max_storage_mb), so the policy is stated in bytes rather than
# inferred from a date rule that clearly did not behave as expected.
#
#   sudo sh /home/axioo/objdet/set-storage-policy.sh 60
#
# Default is 60 GB, roughly six to seven days at the current bitrate.
set -eu

GB=${1:-60}
DB=/var/lib/lightnvr/data/database/lightnvr.db
TS=$(date +%Y%m%d%H%M%S)

printf 'set-storage-policy.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"
case "$GB" in ''|*[!0-9]*) die "size must be a whole number of GB" ;; esac
[ "$GB" -ge 5 ] || die "refusing to cap below 5 GB"
MB=$((GB * 1024))

echo "1. backup"
python3 - "$DB" "/root/lightnvr.db.bak5.$TS" <<'PY'
import sqlite3, sys
s = sqlite3.connect(sys.argv[1]); d = sqlite3.connect(sys.argv[2])
s.backup(d); d.close(); s.close()
PY
echo "   -> /root/lightnvr.db.bak5.$TS"

echo "2. before"
python3 - "$DB" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
for name, rd, ms in con.execute("select name, retention_days, max_storage_mb from streams"):
    print(f"   {name}: retention_days={rd} max_storage_mb={ms}")
con.close()
PY

echo "3. applying retention_days=-1, max_storage_mb=$MB"
systemctl stop lightnvr || die "could not stop lightnvr"
python3 - "$DB" "$MB" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1]); cur = con.cursor()
for sid, name in cur.execute("select id, name from streams").fetchall():
    cur.execute("update streams set retention_days=-1, max_storage_mb=? where id=?", (int(sys.argv[2]), sid))
    print(f"   {name}: retention_days=-1 max_storage_mb={sys.argv[2]}")
con.commit(); con.close()
PY
systemctl start lightnvr || die "lightnvr failed to start"
sleep 3

echo "4. after"
python3 - "$DB" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
for name, rd, ms in con.execute("select name, retention_days, max_storage_mb from streams"):
    print(f"   {name}: retention_days={rd} max_storage_mb={ms} ({ms/1024:.0f} GB)")
con.close()
PY

echo "5. state"
systemctl is-active lightnvr | sed 's/^/   lightnvr: /'
du -sh /var/lib/lightnvr/data/recordings 2>/dev/null | sed 's/^/   recordings: /'
df -h / | tail -1 | sed 's/^/   /'

echo
echo "6. what the previous purge did (last 3 hours of the NVR log)"
journalctl -u lightnvr --since '-3 hours' --no-pager 2>/dev/null \
    | grep -iE "retention|cleanup|purg|delet|storage" | tail -12 | sed 's/^/   /' \
    || echo "   nothing matching in the journal"

echo
echo "done: age retention off, size cap ${GB} GB"
echo "rollback:"
echo "  sudo systemctl stop lightnvr"
echo "  sudo cp /root/lightnvr.db.bak5.$TS $DB && sudo rm -f $DB-wal $DB-shm"
echo "  sudo systemctl start lightnvr"

