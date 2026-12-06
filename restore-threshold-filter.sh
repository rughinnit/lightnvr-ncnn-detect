#!/bin/sh
# restore-threshold-filter.sh
#
# LightNVR does not filter by confidence: it passes confidence_threshold in the
# request URL and stores whatever the detector returns (after zone and class
# filtering only). Sending everything from 1% therefore put 1% detections into
# the database, live view and playback.
#
# This restores the worker that applies the requested threshold.
#
#   sudo sh /home/axioo/objdet/restore-threshold-filter.sh
set -eu

OBJ=/home/axioo/objdet
TS=$(date +%Y%m%d%H%M%S)

printf 'restore-threshold-filter.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -x "$OBJ/nanodet_worker.new" ] || die "$OBJ/nanodet_worker.new missing"

echo "1. backup -> /root/nanodet_worker.bak8.$TS"
cp -p "$OBJ/nanodet_worker" "/root/nanodet_worker.bak8.$TS"

echo "2. installing"
cp "$OBJ/nanodet_worker.new" "$OBJ/.nanodet_worker.staged"
chmod 755 "$OBJ/.nanodet_worker.staged"
mv -f "$OBJ/.nanodet_worker.staged" "$OBJ/nanodet_worker"
echo "   md5 $(md5sum "$OBJ/nanodet_worker" | cut -d' ' -f1)"

echo "3. restarting detectd"
systemctl restart detectd || die "detectd failed to restart"
sleep 30

echo "4. detector output"
journalctl -u detectd --since '-30 seconds' --no-pager 2>/dev/null | grep 'raw ' | tail -3 | sed 's/^.*detectd:/   detectd:/'

echo
echo "5. what LightNVR received (Response preview echoes the body)"
journalctl -u lightnvr --since '-30 seconds' --no-pager 2>/dev/null \
    | grep -o 'Response preview: .*' | tail -2 | cut -c1-160 | sed 's/^/   /'

echo
echo "6. threshold in the request"
journalctl -u lightnvr --since '-30 seconds' --no-pager 2>/dev/null \
    | grep -o 'confidence_threshold=[0-9.]*' | tail -1 | sed 's/^/   /'

SENT=$(journalctl -u detectd --since '-30 seconds' --no-pager 2>/dev/null | grep -o 'raw [0-9]*' | awk '{s+=$2; n++} END{if(n)printf "%.1f", s/n; else print 0}')
echo "   average detections per frame: $SENT"

echo
echo "done: the worker filters at LightNVR's threshold again"
echo "rollback:"
echo "  sudo cp /root/nanodet_worker.bak8.$TS $OBJ/nanodet_worker && sudo systemctl restart detectd"

