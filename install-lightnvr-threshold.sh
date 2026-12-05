#!/bin/sh
# install-lightnvr-threshold.sh
#
# Removes the worker's own floor and takes the threshold verbatim from the
# request, so LightNVR's per-stream detection_threshold is the single control.
#
#   sudo sh /home/axioo/objdet/install-lightnvr-threshold.sh
set -eu

OBJ=/home/axioo/objdet
TS=$(date +%Y%m%d%H%M%S)

printf 'install-lightnvr-threshold.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -x "$OBJ/nanodet_worker.new" ] || die "$OBJ/nanodet_worker.new missing"

echo "1. backup -> /root/nanodet_worker.bak6.$TS"
cp -p "$OBJ/nanodet_worker" "/root/nanodet_worker.bak6.$TS"

echo "2. installing (rename, so the running binary can be replaced)"
cp "$OBJ/nanodet_worker.new" "$OBJ/.nanodet_worker.staged"
chmod 755 "$OBJ/.nanodet_worker.staged"
mv -f "$OBJ/.nanodet_worker.staged" "$OBJ/nanodet_worker"
echo "   md5 $(md5sum "$OBJ/nanodet_worker" | cut -d' ' -f1)"

echo "3. restarting detectd"
systemctl restart detectd || die "detectd failed to restart"
sleep 25

echo "4. verifying"
curl -s --max-time 5 http://127.0.0.1:9001/health || true
echo
journalctl -u detectd -n 4 --no-pager 2>/dev/null | sed 's/^.*detectd:/   detectd:/'

FRAMES=$(journalctl -u detectd --since '-25 seconds' --no-pager 2>/dev/null | grep -c 'thr=' || true)
echo "   frames in 25s: $FRAMES"
[ "$FRAMES" -ge 3 ] || die "detector is not producing frames"

THR=$(journalctl -u detectd --since '-25 seconds' --no-pager 2>/dev/null | grep -o 'thr=[0-9.]*' | tail -1 | cut -d= -f2)
echo "   threshold in use: $THR  (this is LightNVR's per-stream value)"

echo
echo "done: the worker no longer imposes a floor"
echo "rollback:"
echo "  sudo cp /root/nanodet_worker.bak6.$TS $OBJ/nanodet_worker && sudo systemctl restart detectd"

