#!/bin/sh
# secure-rtsp.sh v3
#
# Turn on V380Decoder --secure (RTSP + ONVIF authentication) and keep LightNVR
# able to read the stream afterwards.
#
#   sudo sh /home/axioo/objdet/secure-rtsp.sh
#
# Changes:
#   1. adds --secure to the v380decoder unit
#   2. writes the camera credentials into the LightNVR stream row (url + onvif)
#   3. tightens the LightNVR database to root-only (world-readable today, and it
#      also stores the admin password hash)
#
# Verification uses DESCRIBE, not OPTIONS: this server answers OPTIONS without
# authentication by design and challenges DESCRIBE/SETUP with Basic auth
# (realm="V380 Authentication").
#
# Recording pauses for roughly 20-40 seconds. Any failed check rolls back.
set -eu

UNIT=/etc/systemd/system/v380decoder.service
ENV_FILE=/etc/v380decoder/v380.env
DB=/var/lib/lightnvr/data/database/lightnvr.db
DB_DIR=/var/lib/lightnvr/data/database
TS=$(date +%Y%m%d%H%M%S)

printf 'secure-rtsp.sh v3  (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run with sudo"

if grep -q -- '--secure' "$UNIT"; then
    echo "already enabled: --secure is already in $UNIT"
    exit 0
fi

CAM_USER=74544845
CAM_PASS=""
PID=$(pgrep -f 'V380Decoder --id' | head -1 || true)
if [ -n "$PID" ]; then
    CAM_PASS=$(tr '\0' '\n' < "/proc/$PID/cmdline" | grep -A1 -x -- '--password' | sed -n '2p' || true)
fi
if [ -z "$CAM_PASS" ] && [ -r "$ENV_FILE" ]; then
    CAM_PASS=$(tr -d '\r' < "$ENV_FILE" | sed -n 's/^V380_PASSWORD=//p' | head -1)
fi
[ -n "$CAM_PASS" ] || die "could not read the camera password from the running decoder or $ENV_FILE"
echo "password source: $([ -n "$PID" ] && echo "running process $PID" || echo "$ENV_FILE")"

[ -f "$DB" ] || die "$DB not found"
systemctl is-active --quiet lightnvr || die "lightnvr is not running; start it first"

echo "1. backups"
cp -p "$UNIT" "/root/v380decoder.service.bak.$TS"
if ! python3 - "$DB" "/root/lightnvr.db.bak.$TS" <<'PY'
import sqlite3, sys
src, dst = sys.argv[1], sys.argv[2]
s = sqlite3.connect(src)
d = sqlite3.connect(dst)
s.backup(d)
d.close()
s.close()
PY
then
    die "database backup failed"
fi
echo "   unit -> /root/v380decoder.service.bak.$TS"
echo "   db   -> /root/lightnvr.db.bak.$TS"

rollback() {
    printf 'FAILED: %s\nrolling back\n' "$*" >&2
    systemctl stop lightnvr 2>/dev/null || true
    cp -p "/root/v380decoder.service.bak.$TS" "$UNIT"
    cp -p "/root/lightnvr.db.bak.$TS" "$DB"
    rm -f "$DB-wal" "$DB-shm"
    systemctl daemon-reload
    systemctl restart v380decoder
    systemctl start lightnvr
    sleep 3
    echo "previous state restored; check: systemctl status v380decoder lightnvr" >&2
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
rows = cur.execute("select id, name, url, onvif_username from streams").fetchall()
if not rows:
    raise SystemExit("no streams in database")

for sid, name, url, onvif_user in rows:
    if not url:
        print(f"   {name}: empty url, skipping")
        continue
    host = url.split('//', 1)[-1].split('/', 1)[0]
    if '@' in host:
        print(f"   {name}: url already carries credentials, skipping")
    else:
        parts = urlsplit(url)
        userinfo = f"{quote(user, safe='')}:{quote(password, safe='')}"
        new_url = urlunsplit((parts.scheme, f"{userinfo}@{parts.netloc}",
                              parts.path, parts.query, parts.fragment))
        cur.execute("update streams set url=? where id=?", (new_url, sid))
        print(f"   {name}: url updated")
    if not onvif_user:
        cur.execute("update streams set onvif_username=?, onvif_password=? where id=?",
                    (user, password, sid))
        print(f"   {name}: onvif credentials set")
con.commit()
con.close()
PY
then
    rollback "database update failed"
fi

echo "4. tightening database permissions"
chmod 700 "$DB_DIR"
chmod 600 "$DB" 2>/dev/null || true
if [ -f "$DB-wal" ]; then chmod 600 "$DB-wal"; fi
if [ -f "$DB-shm" ]; then chmod 600 "$DB-shm"; fi
if [ -d "$DB_DIR/lightnvr.db.backups" ]; then
    chmod 700 "$DB_DIR/lightnvr.db.backups"
    chmod 600 "$DB_DIR/lightnvr.db.backups"/* 2>/dev/null || true
fi
if [ -f "$DB_DIR/lightnvr.db.bak" ]; then chmod 600 "$DB_DIR/lightnvr.db.bak"; fi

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
NEWPID=$(pgrep -f 'V380Decoder --id' | head -1 || true)
[ -n "$NEWPID" ] || rollback "decoder is not running"
if ! tr '\0' '\n' < "/proc/$NEWPID/cmdline" | grep -qx -- '--secure'; then
    rollback "the running decoder does not carry --secure"
fi
echo "   decoder pid $NEWPID runs with --secure"

if ! CHECK=$(python3 - "$CAM_USER" "$CAM_PASS" <<'PY'
import base64, socket, sys

user, password = sys.argv[1], sys.argv[2]

def describe(token=None):
    req = ("DESCRIBE rtsp://127.0.0.1:8999/live RTSP/1.0\r\n"
           "CSeq: 1\r\nUser-Agent: probe\r\nAccept: application/sdp\r\n")
    if token:
        req += f"Authorization: Basic {token}\r\n"
    req += "\r\n"
    s = socket.create_connection(("127.0.0.1", 8999), timeout=8)
    s.sendall(req.encode())
    data = s.recv(8192).decode("utf-8", "replace")
    s.close()
    return data.split("\r\n", 1)[0]

anon = describe()
token = base64.b64encode(f"{user}:{password}".encode()).decode()
authed = describe(token)

print(f"anonymous DESCRIBE -> {anon}")
print(f"authenticated DESCRIBE -> {authed}")

ok = ("401" in anon) and ("200" in authed)
sys.exit(0 if ok else 1)
PY
)
then
    echo "$CHECK"
    rollback "RTSP authentication is not behaving as expected"
fi
echo "$CHECK" | sed 's/^/   /'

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
                if len(parts) > 3 and parts[3] == "01" and int(parts[2].split(":")[1], 16) == 8999:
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
[ "$CONNECTED" -eq 1 ] || rollback "no established connection to :8999; the stored credentials are probably rejected"
echo "   LightNVR is connected to the authenticated stream"

systemctl is-active --quiet lightnvr || rollback "lightnvr is not active"

echo
echo "done"
echo "  unit : --secure present"
echo "  db   : $(stat -c '%A %U:%G' "$DB")"
ss -ltn | grep 8999 || true
echo
echo "rollback, if ever needed:"
echo "  sudo cp /root/v380decoder.service.bak.$TS /etc/systemd/system/v380decoder.service"
echo "  sudo systemctl stop lightnvr"
echo "  sudo cp /root/lightnvr.db.bak.$TS $DB && sudo rm -f $DB-wal $DB-shm"
echo "  sudo systemctl daemon-reload && sudo systemctl restart v380decoder && sudo systemctl start lightnvr"

