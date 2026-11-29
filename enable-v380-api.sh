#!/bin/sh
# enable-v380-api.sh
#
# Adds --enable-api to the V380Decoder unit so the REST endpoints exist
# (/api/status, /api/siren/on, /api/light/on, /api/ptz/*). With --secure they
# require the camera credentials, and the port guard keeps 8080 on loopback.
#
#   sudo sh /home/axioo/objdet/enable-v380-api.sh
set -eu

UNIT=/etc/systemd/system/v380decoder.service
ENV_FILE=/etc/v380decoder/v380.env
TS=$(date +%Y%m%d%H%M%S)

printf 'enable-v380-api.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"

if grep -q -- '--enable-api' "$UNIT"; then
    echo "already enabled: --enable-api is present"
    exit 0
fi
grep -q -- '--secure' "$UNIT" || die "--secure is not set; enable it first, otherwise the API would be open"

CAM_USER=74544845
CAM_PASS=""
PID=$(pgrep -f 'V380Decoder --id' | head -1 || true)
if [ -n "$PID" ]; then
    CAM_PASS=$(tr '\0' '\n' < "/proc/$PID/cmdline" | grep -A1 -x -- '--password' | sed -n '2p' || true)
fi
if [ -z "$CAM_PASS" ] && [ -r "$ENV_FILE" ]; then
    CAM_PASS=$(tr -d '\r' < "$ENV_FILE" | sed -n 's/^V380_PASSWORD=//p' | head -1)
fi
[ -n "$CAM_PASS" ] || die "could not read the camera password"

echo "1. backup"
cp -p "$UNIT" "/root/v380decoder.service.bak3.$TS"

rollback() {
    printf 'FAILED: %s\nrestoring the unit\n' "$*" >&2
    cp -p "/root/v380decoder.service.bak3.$TS" "$UNIT"
    systemctl daemon-reload
    systemctl restart v380decoder
    sleep 3
    exit 1
}

echo "2. adding --enable-api"
sed -i 's#--enable-onvif #--enable-onvif --enable-api #' "$UNIT"
grep -q -- '--enable-api' "$UNIT" || rollback "could not edit the unit"
systemctl daemon-reload
systemctl restart v380decoder || rollback "decoder failed to restart"
sleep 4

echo "3. verifying"
NEWPID=$(pgrep -f 'V380Decoder --id' | head -1 || true)
[ -n "$NEWPID" ] || rollback "decoder is not running"
tr '\0' '\n' < "/proc/$NEWPID/cmdline" | grep -qx -- '--enable-api' \
    || rollback "the running process lacks --enable-api"

ANON=$(curl -s -o /dev/null -w '%{http_code}' --max-time 6 http://127.0.0.1:8080/api/status || true)
echo "   /api/status without credentials: $ANON"
[ "$ANON" = "401" ] || rollback "API answered $ANON without credentials, expected 401"

AUTH=$(curl -s --max-time 6 -u "$CAM_USER:$CAM_PASS" -o /tmp/v380-status.json -w '%{http_code}' http://127.0.0.1:8080/api/status || true)
echo "   /api/status with credentials:    $AUTH"
[ "$AUTH" = "200" ] || rollback "authenticated /api/status returned $AUTH"
head -c 300 /tmp/v380-status.json; echo

ONVIF=$(curl -s --max-time 6 -o /tmp/v380-onvif.xml -w '%{http_code}' \
    -H 'Content-Type: application/soap+xml; charset=utf-8' --data-binary @- \
    http://127.0.0.1:8080/onvif/device_service <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"
            xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
  <s:Body><tds:GetSystemDateAndTime/></s:Body>
</s:Envelope>
XML
)
echo "   ONVIF GetSystemDateAndTime:     $ONVIF"
[ "$ONVIF" = "200" ] || rollback "ONVIF stopped answering"

echo "   recorder session: $(python3 - <<'PY'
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
print(n)
PY
)"

echo
echo "done"
echo "  API: http://127.0.0.1:8080/api/*  (Basic auth, camera credentials)"
echo "  siren:      curl -u USER:PASS -X POST 'http://127.0.0.1:8080/api/siren/on?seconds=10'"
echo "  light:      curl -u USER:PASS -X POST http://127.0.0.1:8080/api/light/on"
echo "  port 8080 remains loopback-only (port guard unchanged)"
echo
echo "rollback:"
echo "  sudo cp /root/v380decoder.service.bak3.$TS $UNIT && sudo systemctl daemon-reload && sudo systemctl restart v380decoder"

