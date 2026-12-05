#!/bin/sh
# fix-decoder-boot-order.sh
#
# At boot the decoder crashed 68 times before settling: OnvifDiscovery.Start()
# calls SetMulticastOption and aborts on SocketException while the LAN interface
# still has no address. The unit only ordered itself after network.target, which
# does not wait for DHCP. This adds network-online.target (NetworkManager's
# wait-online is enabled on this host) so the decoder starts once the camera LAN
# is actually up.
#
#   sudo sh /home/axioo/objdet/fix-decoder-boot-order.sh
set -eu

UNIT=/etc/systemd/system/v380decoder.service
TS=$(date +%Y%m%d%H%M%S)

printf 'fix-decoder-boot-order.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"

echo "1. backup -> /root/v380decoder.service.bak4.$TS"
cp -p "$UNIT" "/root/v380decoder.service.bak4.$TS"

echo "2. current ordering"
grep -E "^(After|Wants)=" "$UNIT" | sed 's/^/   /'

if grep -q "network-online.target" "$UNIT"; then
    echo "   already ordered after network-online.target"
else
    echo "3. adding network-online.target"
    # replace the After= line inside [Unit] with one that also waits for the LAN
    python3 - "$UNIT" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
if "Wants=network-online.target" not in s:
    s = s.replace("[Unit]\n", "[Unit]\nWants=network-online.target\n", 1)
s = re.sub(r'^After=.*$', lambda m: m.group(0) if "network-online.target" in m.group(0)
           else m.group(0) + " network-online.target", s, count=1, flags=re.M)
open(p, 'w').write(s)
PY
    grep -E "^(After|Wants)=" "$UNIT" | sed 's/^/   /'
fi

echo "4. reload and restart"
systemctl daemon-reload
systemctl restart v380decoder || die "decoder failed to restart"
sleep 5

echo "5. verifying"
systemctl is-active v380decoder | sed 's/^/   active: /'
ss -ltn | grep -q ':8999' && echo "   RTSP listening on 8999"
journalctl -u v380decoder --since '-20 seconds' --no-pager 2>/dev/null \
    | grep -ciE "Unhandled exception|Failed with result" | sed 's/^/   crash lines since restart: /'
curl -s -o /dev/null -w '   API status (no creds): %{http_code}\n' --max-time 5 http://127.0.0.1:8080/api/status

echo
echo "done. next boot will wait for the LAN before starting the decoder."
echo "rollback:"
echo "  sudo cp /root/v380decoder.service.bak4.$TS $UNIT && sudo systemctl daemon-reload && sudo systemctl restart v380decoder"

