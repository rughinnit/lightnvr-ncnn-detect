#!/bin/sh
# Move the V380 camera password out of the world-readable unit file.
# Run as root: sudo sh /home/axioo/objdet/install-v380-secret.sh
set -eu

UNIT_SRC=/home/axioo/objdet/v380decoder.service.example
ENV_SRC=/home/axioo/objdet/v380.env
UNIT_DST=/etc/systemd/system/v380decoder.service
ENV_DIR=/etc/v380decoder
ENV_DST=$ENV_DIR/v380.env
BACKUP=/root/v380decoder.service.bak.$(date +%Y%m%d%H%M%S)

if [ "$(id -u)" -ne 0 ]; then
    echo "error: run with sudo" >&2
    exit 1
fi

restore() {
    echo "FAILED: restoring the previous unit" >&2
    cp -p "$BACKUP" "$UNIT_DST"
    systemctl daemon-reload
    systemctl restart v380decoder
    sleep 2
    systemctl --no-pager status v380decoder | tail -15 >&2
    echo "previous unit restored; the secret file is at $ENV_DST" >&2
    exit 1
}

echo "1. backing up current unit to $BACKUP"
cp -p "$UNIT_DST" "$BACKUP"

echo "2. installing secret file (root:root, mode 600)"
install -d -m 700 -o root -g root "$ENV_DIR"
install -m 600 -o root -g root "$ENV_SRC" "$ENV_DST"

echo "3. installing hardened unit (mode 600, no password inside)"
install -m 600 -o root -g root "$UNIT_SRC" "$UNIT_DST"
chown root:root "$UNIT_DST"

echo "4. reloading and restarting"
systemctl daemon-reload
systemctl restart v380decoder
sleep 3

PID=$(pgrep -f 'V380Decoder --id' | head -1 || true)
[ -n "$PID" ] || { echo "no V380Decoder process" >&2; restore; }

# if the environment file were unreadable, systemd would pass the literal
# ${V380_PASSWORD} through, and the camera login would silently fail
if tr '\0' '\n' < "/proc/$PID/cmdline" | grep -qF '${V380_PASSWORD}'; then
    echo "variable expansion failed: ${V380_PASSWORD} was not substituted" >&2
    restore
fi

if systemctl is-active --quiet v380decoder && ss -ltn | grep -q ':8999'; then
    echo "OK: v380decoder active, RTSP listening on 8999"
    echo
    echo "permissions now:"
    ls -l "$UNIT_DST" "$ENV_DST"
    echo
    echo "unit references the env var (expected 1): $(grep -c V380_PASSWORD "$UNIT_DST" || true)"
    echo
    echo "last journal lines:"
    journalctl -u v380decoder -n 6 --no-pager | cut -c1-120
else
    restore
fi

