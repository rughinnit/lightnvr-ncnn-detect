#!/bin/sh
# apply-night-policy.sh
#
# Installs the brightness- and motion-aware worker and lowers the stream
# threshold to a floor of 0.15 so the worker's per-frame policy decides:
#
#   daylight, nothing moving   0.35
#   daylight, something moving 0.28
#   night, nothing moving      0.25  (plus contrast stretch)
#   night, something moving    0.15  (plus contrast stretch)
#
#   sudo sh /home/axioo/objdet/apply-night-policy.sh
set -eu

DB=/var/lib/lightnvr/data/database/lightnvr.db
OBJ=/home/axioo/objdet
TS=$(date +%Y%m%d%H%M%S)
FLOOR=0.15

printf 'apply-night-policy.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -x "$OBJ/nanodet_worker.new" ] || die "$OBJ/nanodet_worker.new missing"

echo "1. backups"
cp -p "$OBJ/nanodet_worker" "/root/nanodet_worker.bak.$TS"
python3 - "$DB" "/root/lightnvr.db.bak4.$TS" <<'PY'
import sqlite3, sys
s = sqlite3.connect(sys.argv[1]); d = sqlite3.connect(sys.argv[2])
s.backup(d); d.close(); s.close()
PY
echo "   worker -> /root/nanodet_worker.bak.$TS"
echo "   db     -> /root/lightnvr.db.bak4.$TS"

rollback() {
    printf 'FAILED: %s\nrolling back\n' "$*" >&2
    systemctl stop lightnvr 2>/dev/null || true
    cp -p "/root/nanodet_worker.bak.$TS" "$OBJ/nanodet_worker"
    cp -p "/root/lightnvr.db.bak4.$TS" "$DB"
    rm -f "$DB-wal" "$DB-shm"
    systemctl restart detectd
    systemctl start lightnvr
    sleep 3
    exit 1
}

echo "2. installing the new worker"
# a running binary cannot be overwritten in place (ETXTBSY); stage then rename,
# which swaps the inode and leaves the running process on the old one
cp "$OBJ/nanodet_worker.new" "$OBJ/.nanodet_worker.staged"
chmod 755 "$OBJ/.nanodet_worker.staged"
mv -f "$OBJ/.nanodet_worker.staged" "$OBJ/nanodet_worker"
echo "   installed $(md5sum "$OBJ/nanodet_worker" | cut -d' ' -f1)"

echo "3. setting the stream threshold floor to $FLOOR"
systemctl stop lightnvr || rollback "could not stop lightnvr"
python3 - "$DB" "$FLOOR" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1]); cur = con.cursor()
for sid, name in cur.execute("select id, name from streams").fetchall():
    cur.execute("update streams set detection_threshold=? where id=?", (float(sys.argv[2]), sid))
    print(f"   {name}: detection_threshold={sys.argv[2]} (floor; worker decides per frame)")
con.commit(); con.close()
PY
systemctl start lightnvr || rollback "lightnvr failed to start"

echo "4. restarting the detector"
systemctl restart detectd || rollback "detectd failed to restart"

echo "5. observing 45 seconds"
sleep 45
curl -s --max-time 5 http://127.0.0.1:9001/health || true
echo
journalctl -u detectd -n 6 --no-pager 2>/dev/null | sed 's/^/  /'

python3 - <<'PY' || rollback "recorder not connected"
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
print(f"  recorder sessions: {n}")
sys.exit(0 if n else 1)
PY

echo
echo "done"
echo "  night frames for later model evaluation: $OBJ/night-frames (max 100, 1 per 15 s)"
echo
echo "rollback:"
echo "  sudo systemctl stop lightnvr"
echo "  sudo cp /root/nanodet_worker.bak.$TS $OBJ/nanodet_worker"
echo "  sudo cp /root/lightnvr.db.bak4.$TS $DB && sudo rm -f $DB-wal $DB-shm"
echo "  sudo systemctl restart detectd && sudo systemctl start lightnvr"

