#!/bin/sh
# apply-nvr-hardening.sh
#
# One pass over the recommendations:
#   1. cap recording retention at 7 days (disk is at 90%, 114 GB of clips)
#   2. point the stream at 127.0.0.1 and restrict 8999/8080 to loopback
#   3. switch the detector to YOLO11n at 640, threshold 0.35, person filter
#   4. hide other users' processes so the camera password leaves ps output
#
#   sudo sh /home/axioo/objdet/apply-nvr-hardening.sh
#
# Backups: unit files, database, fstab. Any failed verification restores the
# database and unit files and removes the firewall table.
set -eu

UNIT=/etc/systemd/system/v380decoder.service
DETECTD_UNIT=/etc/systemd/system/detectd.service
DB=/var/lib/lightnvr/data/database/lightnvr.db
DB_DIR=/var/lib/lightnvr/data/database
NFT_DIR=/etc/nftables.d
NFT_FILE=$NFT_DIR/lightnvr-portguard.nft
GUARD_UNIT=/etc/systemd/system/lightnvr-portguard.service
FSTAB=/etc/fstab
TS=$(date +%Y%m%d%H%M%S)
RETENTION_DAYS=7
DETECTION_THRESHOLD=0.35
OBJECT_FILTER=include
OBJECT_LIST=person

printf 'apply-nvr-hardening.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -f "$DB" ] || die "$DB not found"
[ -f /home/axioo/objdet/detectd.service ] || die "detectd.service missing"

echo "1. backups"
cp -p "$UNIT" "/root/v380decoder.service.bak2.$TS"
cp -p "$DETECTD_UNIT" "/root/detectd.service.bak.$TS" 2>/dev/null || true
cp -p "$FSTAB" "/root/fstab.bak.$TS"
python3 - "$DB" "/root/lightnvr.db.bak2.$TS" <<'PY'
import sqlite3, sys
s = sqlite3.connect(sys.argv[1]); d = sqlite3.connect(sys.argv[2])
s.backup(d); d.close(); s.close()
PY
echo "   db -> /root/lightnvr.db.bak2.$TS"

rollback() {
    printf 'FAILED: %s\nrolling back\n' "$*" >&2
    systemctl stop lightnvr 2>/dev/null || true
    cp -p "/root/lightnvr.db.bak2.$TS" "$DB"
    rm -f "$DB-wal" "$DB-shm"
    cp -p "/root/v380decoder.service.bak2.$TS" "$UNIT"
    if [ -f "/root/detectd.service.bak.$TS" ]; then
        cp -p "/root/detectd.service.bak.$TS" "$DETECTD_UNIT"
    fi
    cp -p "/root/fstab.bak.$TS" "$FSTAB"
    /usr/sbin/nft delete table inet lightnvr_portguard 2>/dev/null || true
    systemctl disable --now lightnvr-portguard 2>/dev/null || true
    rm -f "$NFT_FILE" "$GUARD_UNIT"
    systemctl daemon-reload
    systemctl restart v380decoder detectd
    systemctl start lightnvr
    mount -o remount,hidepid=0,nosuid,nodev,noexec /proc 2>/dev/null || true
    sleep 3
    echo "previous state restored" >&2
    exit 1
}

echo "2. stopping lightnvr for the database update"
systemctl stop lightnvr || rollback "could not stop lightnvr"

echo "3. retention, local stream address, detection settings"
if ! python3 - "$DB" "$RETENTION_DAYS" "$DETECTION_THRESHOLD" "$OBJECT_FILTER" "$OBJECT_LIST" <<'PY'
import sqlite3, sys
from urllib.parse import urlsplit, urlunsplit

db = sys.argv[1]
retention = int(sys.argv[2])
threshold = float(sys.argv[3])
obj_filter = sys.argv[4]
obj_list = sys.argv[5]

con = sqlite3.connect(db)
cur = con.cursor()
rows = cur.execute("select id, name, url, detection_threshold, detection_object_filter from streams").fetchall()
if not rows:
    raise SystemExit("no streams")

for sid, name, url, thr, flt in rows:
    cur.execute("update streams set retention_days=? where id=?", (retention, sid))
    print(f"   {name}: retention_days={retention}")

    if url:
        parts = urlsplit(url)
        userinfo, sep, hostport = parts.netloc.rpartition('@')
        host, _, port = hostport.partition(':')
        if host not in ('127.0.0.1', 'localhost'):
            netloc = (userinfo + '@' if sep else '') + '127.0.0.1' + (':' + port if port else '')
            new_url = urlunsplit((parts.scheme, netloc, parts.path, parts.query, parts.fragment))
            cur.execute("update streams set url=? where id=?", (new_url, sid))
            print(f"   {name}: url host -> 127.0.0.1")

    cur.execute("update streams set detection_threshold=?, detection_object_filter=?, detection_object_filter_list=? where id=?",
                (threshold, obj_filter, obj_list, sid))
    print(f"   {name}: threshold={threshold} filter={obj_filter}:{obj_list}")

con.commit()
con.close()
PY
then
    rollback "database update failed"
fi

echo "4. switching the detector to YOLO11n (640)"
cp /home/axioo/objdet/detectd.service "$DETECTD_UNIT"
chmod 644 "$DETECTD_UNIT"
grep -q 'DETECTD_MODEL=yolo11' "$DETECTD_UNIT" || rollback "detectd unit lacks the model switch"
systemctl daemon-reload
systemctl restart detectd || rollback "detectd failed to restart"

echo "5. restricting 8999 and 8080 to loopback"
mkdir -p "$NFT_DIR"
cat > "$NFT_FILE" <<'EOF'
table inet lightnvr_portguard {
    chain input {
        type filter hook input priority 0; policy accept;
        iifname != "lo" tcp dport { 8999, 8080 } drop
    }
}
EOF
cat > "$GUARD_UNIT" <<'EOF'
[Unit]
Description=Restrict V380 RTSP/ONVIF ports to loopback
After=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c '/usr/sbin/nft delete table inet lightnvr_portguard 2>/dev/null || true; /usr/sbin/nft -f /etc/nftables.d/lightnvr-portguard.nft'
ExecStop=/bin/sh -c '/usr/sbin/nft delete table inet lightnvr_portguard 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now lightnvr-portguard || rollback "could not install the port guard"
/usr/sbin/nft list table inet lightnvr_portguard >/dev/null 2>&1 || rollback "port guard table missing"

echo "6. hiding other users' processes in /proc"
if ! grep -qE '^[[:space:]]*proc[[:space:]]+/proc[[:space:]]' "$FSTAB"; then
    echo 'proc /proc proc defaults,hidepid=2 0 0' >> "$FSTAB"
fi
mount -o remount,hidepid=2,nosuid,nodev,noexec /proc || rollback "could not remount /proc with hidepid"

echo "7. starting lightnvr"
systemctl start lightnvr || rollback "lightnvr failed to start"

echo "8. verifying"
sleep 3
DET=$(curl -s --max-time 5 http://127.0.0.1:9001/health || true)
echo "   detector: $DET"
case "$DET" in
    *yolo11*) ;;
    *) rollback "detector is not reporting yolo11" ;;
esac

RTSP=$(python3 - <<'PY'
import socket
req = "DESCRIBE rtsp://127.0.0.1:8999/live RTSP/1.0\r\nCSeq: 1\r\nAccept: application/sdp\r\n\r\n"
try:
    s = socket.create_connection(("127.0.0.1", 8999), timeout=6)
    s.sendall(req.encode())
    print(s.recv(4096).decode("utf-8", "replace").split("\r\n", 1)[0])
    s.close()
except Exception as exc:
    print(f"error: {exc}")
PY
)
echo "   anonymous RTSP on loopback: $RTSP"
case "$RTSP" in
    *401*) ;;
    *) rollback "RTSP no longer challenges on loopback" ;;
esac

echo "   waiting for the recorder to reconnect"
CONNECTED=0
for i in $(seq 1 40); do
    if python3 - <<'PY'
import sys
ok = False
for path in ("/proc/net/tcp", "/proc/net/tcp6"):
    try:
        with open(path) as fh:
            next(fh)
            for line in fh:
                p = line.split()
                if len(p) > 3 and p[3] == "01" and int(p[2].split(":")[1], 16) == 8999:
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
[ "$CONNECTED" -eq 1 ] || rollback "recorder did not reconnect to 8999"
echo "   recorder connected"

echo "   port guard:"
/usr/sbin/nft list table inet lightnvr_portguard | sed 's/^/     /'
echo "   /proc options: $(findmnt -no OPTIONS /proc)"
echo "   database: $(stat -c '%A %U:%G' "$DB")"

echo
echo "done"
echo "  stream url host, retention, threshold and filter updated"
echo "  detector: YOLO11n 640, person filter, threshold 0.35"
echo "  firewall: 8999/8080 loopback only"
echo "  /proc: hidepid=2"
echo
echo "revert everything:"
echo "  sudo systemctl stop lightnvr"
echo "  sudo cp /root/lightnvr.db.bak2.$TS $DB && sudo rm -f $DB-wal $DB-shm"
echo "  sudo cp /root/v380decoder.service.bak2.$TS $UNIT"
echo "  sudo systemctl disable --now lightnvr-portguard && sudo rm -f $NFT_FILE $GUARD_UNIT"
echo "  sudo cp /root/fstab.bak.$TS $FSTAB && sudo mount -o remount,hidepid=0,nosuid,nodev,noexec /proc"
echo "  sudo systemctl daemon-reload && sudo systemctl start lightnvr"

