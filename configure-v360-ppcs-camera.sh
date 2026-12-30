#!/bin/sh
# configure-v360-ppcs-camera.sh - add a V360 Pro / FH8616 camera through the
# native PPCS -> RTSP decoder (rughinnit/v360-FH8616-ppcs2rtsp-decoder).
#
# The camera exposes only proprietary PPCS over UDP, so a decoder binary turns
# it into a local RTSP stream. LightNVR then records and detects from that
# local stream. The decoder runs on loopback port 8556 because LightNVR's
# go2rtc already owns 127.0.0.1:8554; go2rtc re-streams it as <stream> with
# #video=copy#audio=aac so MP4 recording gets AAC instead of G.711A.
#
#   sudo sh configure-v360-ppcs-camera.sh \
#     --user toshiba \
#     --camera-ip 192.168.1.102 --camera-port 32108 \
#     --password-file /root/v360-password --did CFEOA-XXXXXX-XXXXX
#
# Do not commit the password. Keep RTSP and the unauthenticated HTTP/ONVIF APIs
# on loopback or behind the nftables port guard; the decoder has no auth.
# v0.2.0 includes an ONVIF server on 8000; LightNVR uses it for live-view PTZ
# and imaging controls (profile_main).
set -eu

NVR_USER=toshiba
STREAM=v360
CAMERA_IP=192.168.1.102
CAMERA_PORT=32108
PASSWORD=""
PASSWORD_FILE=""
DID=""
RESOLUTION=1
RTSP_HOST=127.0.0.1
RTSP_PORT=8556
RTSP_PATH=/v360
HTTP_PORT=8080
ONVIF_PORT=8000
ONVIF_IP=127.0.0.1
AUDIO=1
DETECT_INTERVAL=5
THRESHOLD=0.25
MAX_STORAGE_MB=50000
RELEASE_TAG=v0.2.0
DECODER_REPO=rughinnit/v360-FH8616-ppcs2rtsp-decoder
DB=/var/lib/lightnvr/data/database/lightnvr.db
LIGHTNVR_URL="http://localhost:9001/api/v1/detect"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --user) NVR_USER=$2; shift 2 ;;
        --stream) STREAM=$2; shift 2 ;;
        --camera-ip) CAMERA_IP=$2; shift 2 ;;
        --camera-port) CAMERA_PORT=$2; shift 2 ;;
        --password) PASSWORD=$2; shift 2 ;;
        --password-file) PASSWORD_FILE=$2; shift 2 ;;
        --did) DID=$2; shift 2 ;;
        --resolution) RESOLUTION=$2; shift 2 ;;
        --rtsp-host) RTSP_HOST=$2; shift 2 ;;
        --rtsp-port) RTSP_PORT=$2; shift 2 ;;
        --rtsp-path) RTSP_PATH=$2; shift 2 ;;
        --http-port) HTTP_PORT=$2; shift 2 ;;
        --onvif-port) ONVIF_PORT=$2; shift 2 ;;
        --onvif-ip) ONVIF_IP=$2; shift 2 ;;
        --no-audio) AUDIO=0; shift ;;
        --detect-interval) DETECT_INTERVAL=$2; shift 2 ;;
        --threshold) THRESHOLD=$2; shift 2 ;;
        --max-storage-mb) MAX_STORAGE_MB=$2; shift 2 ;;
        --release) RELEASE_TAG=$2; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -n "$PASSWORD" ] || [ -n "$PASSWORD_FILE" ] || die "--password or --password-file is required"
if [ -n "$PASSWORD_FILE" ]; then
    [ -r "$PASSWORD_FILE" ] || die "cannot read $PASSWORD_FILE"
    PASSWORD=$(sed -n '1p' "$PASSWORD_FILE" | tr -d '\r\n')
fi
[ -n "$PASSWORD" ] || die "empty camera password"
id "$NVR_USER" >/dev/null 2>&1 || die "no such user: $NVR_USER"
[ -f "$DB" ] || die "LightNVR database not found: $DB"
case "$RTSP_PATH" in /*) ;; *) die "--rtsp-path must start with /" ;; esac
case "$DETECT_INTERVAL" in ''|*[!0-9]*|0) die "--detect-interval must be a positive integer" ;; esac
[ "$DETECT_INTERVAL" -ge 1 ] || die "--detect-interval must be >= 1"

TS=$(date +%Y%m%d%H%M%S)
BK=/root/v360-ppcs-$TS
mkdir -p "$BK"
cp -a "$DB" "$BK/lightnvr.db"

echo "== installing v360_rtsp_native $RELEASE_TAG =="
URL="https://github.com/$DECODER_REPO/releases/download/$RELEASE_TAG"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
curl -fsSL -o "$TMP/v360_rtsp_native" "$URL/v360_rtsp_native-linux-x86_64"
curl -fsSL -o "$TMP/v360_rtsp_native.sha256" "$URL/v360_rtsp_native-linux-x86_64.sha256"
EXPECTED=$(awk '{print $1; exit}' "$TMP/v360_rtsp_native.sha256")
ACTUAL=$(sha256sum "$TMP/v360_rtsp_native" | awk '{print $1}')
[ -n "$EXPECTED" ] && [ "$EXPECTED" = "$ACTUAL" ] || die "sha256 mismatch for decoder binary"
install -d -m 755 /opt/v360-rtsp /etc/v360-rtsp /var/log/v360-rtsp
install -m 755 "$TMP/v360_rtsp_native" /opt/v360-rtsp/v360_rtsp_native

echo "== writing decoder config =="
PASSWORD="$PASSWORD" CAMERA_IP="$CAMERA_IP" CAMERA_PORT="$CAMERA_PORT" DID="$DID" \
RESOLUTION="$RESOLUTION" RTSP_HOST="$RTSP_HOST" RTSP_PORT="$RTSP_PORT" \
RTSP_PATH="$RTSP_PATH" HTTP_PORT="$HTTP_PORT" ONVIF_PORT="$ONVIF_PORT" \
ONVIF_IP="$ONVIF_IP" AUDIO="$AUDIO" \
python3 - <<'PY'
import json, os
e = os.environ
cfg = {
    "camera_ip": e['CAMERA_IP'],
    "camera_port": int(e['CAMERA_PORT']),
    "password": e['PASSWORD'],
    "did": e['DID'],
    "resolution": int(e['RESOLUTION']),
    "host": e['RTSP_HOST'],
    "port": int(e['RTSP_PORT']),
    "path": e['RTSP_PATH'],
    "http_port": int(e['HTTP_PORT']),
    "onvif_port": int(e['ONVIF_PORT']),
    "onvif_ip": e['ONVIF_IP'],
    "audio": e['AUDIO'] == '1',
}
with open('/etc/v360-rtsp/v360_rtsp.json', 'w', encoding='utf-8') as fh:
    json.dump(cfg, fh, indent=2)
    fh.write('\n')
PY
chown "$NVR_USER:$NVR_USER" /etc/v360-rtsp/v360_rtsp.json
chmod 600 /etc/v360-rtsp/v360_rtsp.json

echo "== installing runit service =="
mkdir -p /etc/sv/v360-rtsp/log
cat > /etc/sv/v360-rtsp/run <<EOF
#!/bin/sh
exec 2>&1
exec chpst -u $NVR_USER /opt/v360-rtsp/v360_rtsp_native --config /etc/v360-rtsp/v360_rtsp.json
EOF
chmod 755 /etc/sv/v360-rtsp/run
cat > /etc/sv/v360-rtsp/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/v360-rtsp
EOF
chmod 755 /etc/sv/v360-rtsp/log/run
if [ ! -e /etc/service/v360-rtsp ]; then
    ln -s /etc/sv/v360-rtsp /etc/service/v360-rtsp
    sleep 6
else
    sv restart /etc/service/v360-rtsp || true
    sleep 4
fi
sv status /etc/service/v360-rtsp || true
tail -8 /var/log/v360-rtsp/current 2>/dev/null || true

echo "== updating LightNVR stream '$STREAM' =="
sv down /etc/service/lightnvr 2>/dev/null || true
sleep 2
STREAM="$STREAM" CAMERA_IP="$CAMERA_IP" CAMERA_PORT="$CAMERA_PORT" \
RESOLUTION="$RESOLUTION" RTSP_HOST="$RTSP_HOST" RTSP_PORT="$RTSP_PORT" \
RTSP_PATH="$RTSP_PATH" ONVIF_PORT="$ONVIF_PORT" DETECT_INTERVAL="$DETECT_INTERVAL" \
THRESHOLD="$THRESHOLD" MAX_STORAGE_MB="$MAX_STORAGE_MB" DB="$DB" \
LIGHTNVR_URL="$LIGHTNVR_URL" python3 - <<'PY'
import os, sqlite3, uuid
e = os.environ
db = e['DB']
stream = e['STREAM']
rtsp_url = f"rtsp://{e['RTSP_HOST']}:{e['RTSP_PORT']}{e['RTSP_PATH']}"
override = f"ffmpeg:{rtsp_url}#video=copy#audio=aac"
detect_url = f"rtsp://127.0.0.1:8554/{stream}"
con = sqlite3.connect(db)
con.row_factory = sqlite3.Row
cur = con.cursor()
base = cur.execute("select * from streams where name='cctv'").fetchone()
data = {k: base[k] for k in base.keys()} if base else {}
data.pop('id', None)
existing = cur.execute("select * from streams where name=?", (stream,)).fetchone()
if existing:
    data = {k: existing[k] for k in existing.keys()}
    data.pop('id', None)
def or_default(key, value):
    data[key] = value
or_default('name', stream)
or_default('url', rtsp_url)
or_default('enabled', 1)
or_default('streaming_enabled', 1)
or_default('width', 1280)
or_default('height', 720)
or_default('fps', 15)
or_default('codec', 'h264')
or_default('priority', 5)
or_default('record', 1)
or_default('segment_duration', 30)
or_default('detection_based_recording', 1)
or_default('detection_model', 'api-detection')
or_default('detection_threshold', float(e['THRESHOLD']))
or_default('detection_interval', int(e['DETECT_INTERVAL']))
or_default('pre_detection_buffer', 10)
or_default('post_detection_buffer', 30)
or_default('protocol', 0)
or_default('is_onvif', 1)
or_default('record_audio', 1)
or_default('detection_api_url', e['LIGHTNVR_URL'])
or_default('backchannel_enabled', 0)
or_default('retention_days', -1)
or_default('detection_retention_days', 90)
or_default('max_storage_mb', int(e['MAX_STORAGE_MB']))
or_default('ptz_enabled', 1)
or_default('ptz_max_x', 0)
or_default('ptz_max_y', 0)
or_default('ptz_max_z', 0)
or_default('ptz_has_home', 1)
or_default('onvif_username', '')
or_default('onvif_password', '')
or_default('onvif_profile', 'profile_main')
or_default('onvif_port', int(e['ONVIF_PORT']))
or_default('detection_object_filter', 'none')
or_default('detection_object_filter_list', '')
or_default('sub_stream_url', '')
or_default('go2rtc_source_override', override)
or_default('detection_url', detect_url)
or_default('tags', stream)
or_default('playback_transport', 'auto')
or_default('eptz_config', '')
if not existing:
    data['camera_uuid'] = str(uuid.uuid4())
    cols = ','.join(data.keys())
    ph = ','.join('?' for _ in data)
    cur.execute(f"insert into streams ({cols}) values ({ph})", list(data.values()))
else:
    cur.execute("update streams set  url=?, width=?, height=?, fps=?, codec=?, record=?, record_audio=?, "
                "segment_duration=?, detection_based_recording=?, detection_model=?, detection_threshold=?, "
                "detection_interval=?, detection_url=?, sub_stream_url=?, go2rtc_source_override=?, "
                "is_onvif=1, onvif_port=?, onvif_profile='profile_main', onvif_username='', onvif_password='', "
                "ptz_enabled=1, ptz_has_home=1, "
                "max_storage_mb=?, enabled=1, streaming_enabled=1 where name=?",
                (rtsp_url, 1280, 720, 15, 'h264', 1, 1, 30, 1, 'api-detection', float(e['THRESHOLD']),
                 int(e['DETECT_INTERVAL']), detect_url, '', override, int(e['ONVIF_PORT']),
                 int(e['MAX_STORAGE_MB']), stream))
con.commit()
for r in cur.execute("select id,name,url,detection_url,detection_interval,max_storage_mb,is_onvif,onvif_port,onvif_profile,ptz_enabled,go2rtc_source_override from streams where name=?", (stream,)):
    print('STREAM', tuple(r))
con.close()
PY

echo "== starting LightNVR =="
sv up /etc/service/lightnvr
sleep 6
sv status /etc/service/lightnvr || true
echo "backup: $BK"
