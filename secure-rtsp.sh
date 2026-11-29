#!/bin/sh
# Turn on V380Decoder --secure (RTSP + ONVIF authentication) and keep LightNVR
# able to read the stream afterwards.
#
#   sudo sh /home/axioo/objdet/secure-rtsp.sh
#
# What it changes:
#   1. adds --secure to the v380decoder unit
#   2. puts the camera credentials into the LightNVR stream row (url + onvif)
#   3. tightens the LightNVR database to root-only (it is world-readable now,
#      and it also stores the admin password hash)
#
# Recording pauses for roughly 20-40 seconds. Any failed check rolls everything
# back automatically.
set -eu

UNIT=/etc/systemd/system/v380decoder.service
ENV_FILE=/etc/v380decoder/v380.env
DB=/var/lib/lightnvr/data/database/lightnvr.db
DB_DIR=/var/lib/lightnvr/data/database
TS=$(date +%Y%m%d%H%M%S)

die() { echo "error: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run with sudo"

if grep -q -- '--secure' "$UNIT"; then
    echo "already enabled: --secure is present in $UNIT"
    exit 0
fi

[ -f "$ENV_FILE" ] || die "$ENV_FILE missing; run install-v380-secret.sh first"
# shellcheck disable=SC1090
. "$ENV_FILE"
[ -n "${V380_PASSWORD:-}" ] || die "V380_PASSWORD is empty in $ENV_FILE"

CAM_USER=74544845
CAM_PASS=$V380_PASSWORD

echo "1. backups"
cp -p "$UNIT" "/root/v380decoder.service.bak.$TS"
python3 - "$DB" "/root/lightnvr.db.bak.$TS" <<'PY'
import sqlite3, sys
src, dst = sys.argv[1], sys.argv[2]
s = sqlite3.connect(src)
d = sqlite3.connect(dst)
s.backup(d)
d.close()
s.close()
PY
echo "   unit -> /root/v380decoder.service.bak.$TS"
echo "   db   -> /root/lightnvr.db.bak.$TS"

rollback() {
    echo "FAILED: $*" >&2
    echo "rolling back" >&2
    systemctl stop lightnvr 2>/dev/null || true
    cp -p "/root/v380decoder.service.bak.$TS" "$UNIT"
    cp -p "/root/lightnvr.db.bak.$TS" "$DB"
    rm -f "$DB-wal" "$DB-shm"
    systemctl daemon-reload
    systemctl restart v380decoder
    systemctl start lightnvr
    sleep 3
    echo "restored previous state; check: systemctl status v380decoder lightnvr" >&2
    exit 1
}

echo "2. stopping lightnvr"
systemctl stop lightnvr || rollback "could not stop lightnvr"

echo "3. storing credentials in the stream row"
if ! python3 - "$DB" "$CAM_USER" "$CAM_PASS" <<'PY'
import sqlite3, sys
from urllib.parse import urlsplit, urlunsplit, quote

db, user, password = sys.argv[1], sys.argv[2], sys.argv[3]
con = sqlite3.connect(db)
cur = con.cursor()
rows = cur.execute("select id, name, url, onvif_username, onvif_password from streams").fetchall()
if not rows:
    raise SystemExit("no streams in database")

for sid, name, url, ou, op in rows:
    if not url or '@' in url.split('//', 1)[-1].split('/', 1)[0]:
        print(f"   {name}: url already carries credentials, skipping")
    else:
        parts = urlsplit(url)
        userinfo = f"{quote(user, safe='')}:{quote(password, safe='')}"
        netloc = f"{userinfo}@{parts.netloc}"
        new_url = urlunsplit((parts.scheme, netloc, parts.path, parts.query, parts.fragment))
        cur.execute("update streams set url=? where id=?", (new_url, sid))
        print(f"   {name}: url updated (credentials redacted here)")
    if not ou:
        cur.execute("update streams set onvif_username=?, onvif_password=? where id=?",
                    (user, password, sid))
        print(f"   {name}: onvif credentials set")
con.commit()
con.close()
PY
then
    rollback "database update failed"
fi

echo "4. tightening database permissions (it holds the admin hash and the camera password)"
chmod 700 "$DB_DIR"
chmod 600 "$DB" 2>/dev/null || true
if [ -f "$DB-wal" ]; then chmod 600 "$DB-wal"; fi
if [ -f "$DB-shm" ]; then chmod 600 "$DB-shm"; fi
chmod 700 "$DB_DIR/lightnvr.db.backups" 2>/dev/null || true
chmod 600 "$DB_DIR"/lightnvr.db.backups/* 2>/dev/null || true
chmod 600 "$DB_DIR/lightnvr.db.bak" 2>/dev/null || true

echo "5. enabling --secure in the unit"
sed -i 's#--enable-onvif #--enable-onvif --secure #' "$UNIT"
grep -q -- '--secure' "$UNIT" || rollback "could not edit the unit"
systemctl daemon-reload

echo "6. restarting services"
systemctl restart v380decoder || rollback "v380decoder failed to restart"
sleep 3
systemctl start lightnvr || rollback "lightnvr failed to start"

echo "7. verifying"
sleep 2
RESULT=$(python3 - <<'PY'
import socket

def rtsp_status():
    req = "OPTIONS rtsp://127.0.0.1:8999/live RTSP/1.0\r\nCSeq: 1\r\n\r\n"
    try:
        s = socket.create_connection(("127.0.0.1", 8999), timeout=6)
        s.sendall(req.encode())
        data = s.recv(4096).decode("utf-8", "replace")
        s.close()
        return data.split("\r\n", 1)[0]
    except Exception as exc:
        return f"error: {exc}"

print(rtsp_status())
PY
)
echo "   anonymous OPTIONS -> $RESULT"
case "$RESULT" in
    *401*) ;;
    *) rollback "anonymous RTSP request was not rejected (got: $RESULT)" ;;
esac

echo "   waiting for LightNVR to authenticate against 8999"
CONNECTED=0
for i in $(seq 1 45); do
    if python3 - <<'PY'
import sys
ok = False
for path in ("/proc/net/tcp", "/proc/net/tcp6"):
    try:
        with open(path) as fh:
            next(fh)
            for line in fh:
                parts = line.split()
                if len(parts) > 3 and parts[3] == "01":
                    if int(parts[2].split(":")[1], 16) == 8999:
                        ok = True
    except FileNotFoundError:
        pass
sys.exit(0 if ok else 1)
PY
    then
        CONNECTED=1
        break
    fi
    sleep 1
done
[ "$CONNECTED" -eq 1 ] || rollback "no established connection to :8999; credentials are probably not being accepted"
echo "   LightNVR is connected to the authenticated stream"

systemctl is-active --quiet lightnvr || rollback "lightnvr is not active"

echo
echo "done"
echo "  unit: $(grep -o -- '--secure' "$UNIT" | head -1) present"
echo "  db  : $(stat -c '%A %U:%G' "$DB")"
ss -ltn | grep 8999 || true
echo
echo "rollback, if ever needed:"
echo "  sudo cp /root/v380decoder.service.bak.$TS /etc/systemd/system/v380decoder.service"
echo "  sudo systemctl stop lightnvr && sudo cp /root/lightnvr.db.bak.$TS $DB && rm -f $DB-wal $DB-shm"
echo "  sudo systemctl daemon-reload && sudo systemctl restart v380decoder && sudo systemctl start lightnvr"

