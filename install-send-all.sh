#!/bin/sh
# install-send-all.sh
#
# The worker stops deciding: it reports every detection down to 0.01 and lets
# LightNVR apply its per-stream threshold. Verifies that the detector now sends
# many boxes while LightNVR still stores only the ones above its threshold.
#
#   sudo sh /home/axioo/objdet/install-send-all.sh
set -eu

OBJ=/home/axioo/objdet
TS=$(date +%Y%m%d%H%M%S)

printf 'install-send-all.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -x "$OBJ/nanodet_worker.new" ] || die "$OBJ/nanodet_worker.new missing"

echo "1. backup -> /root/nanodet_worker.bak7.$TS"
cp -p "$OBJ/nanodet_worker" "/root/nanodet_worker.bak7.$TS"

echo "2. installing (rename)"
cp "$OBJ/nanodet_worker.new" "$OBJ/.nanodet_worker.staged"
chmod 755 "$OBJ/.nanodet_worker.staged"
mv -f "$OBJ/.nanodet_worker.staged" "$OBJ/nanodet_worker"
echo "   md5 $(md5sum "$OBJ/nanodet_worker" | cut -d' ' -f1)"

echo "3. restarting detectd"
systemctl restart detectd || die "detectd failed to restart"
sleep 30

echo "4. what the detector sends"
journalctl -u detectd --since '-30 seconds' --no-pager 2>/dev/null | grep 'raw ' | tail -3 | sed 's/^.*detectd:/   detectd:/'

SENT=$(journalctl -u detectd --since '-30 seconds' --no-pager 2>/dev/null | grep -o 'raw [0-9]*' | awk '{s+=$2; n++} END{if(n)printf "%.1f", s/n; else print 0}')
echo "   average detections sent per frame: $SENT"

echo "5. what LightNVR stores"
STORED=$(journalctl -u lightnvr --since '-30 seconds' --no-pager 2>/dev/null | grep -c 'Detection: .* at \[')
CYCLES=$(journalctl -u lightnvr --since '-30 seconds' --no-pager 2>/dev/null | grep -c 'Running detection')
echo "   detection cycles: $CYCLES, stored detections: $STORED"

[ "$CYCLES" -ge 3 ] || die "LightNVR is not running detection"
if [ "$STORED" -gt $((CYCLES * 10)) ]; then
    echo "   warning: LightNVR stored many more detections than cycles; check its threshold" >&2
fi

echo
echo "done: the worker reports everything from 0.01, LightNVR decides what to keep"
echo "rollback:"
echo "  sudo cp /root/nanodet_worker.bak7.$TS $OBJ/nanodet_worker && sudo systemctl restart detectd"

