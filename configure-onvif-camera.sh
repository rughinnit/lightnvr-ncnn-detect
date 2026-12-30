#!/bin/sh
# configure-onvif-camera.sh - point LightNVR at a native ONVIF/RTSP camera.
#
# Use this instead of the V380Decoder path when the camera speaks RTSP and
# ONVIF directly. It updates the existing stream row (or creates cctv), removes
# the V380Decoder service when asked, and lets LightNVR regenerate go2rtc.yaml
# with main and sub streams. Recording uses the main stream; detection uses the
# sub stream when present so the detector does not decode the full-resolution
# stream.
#
#   sudo sh configure-onvif-camera.sh \
#     --user toshiba \
#     --main-rtsp rtsp://192.168.1.103:554/live/ch00_0 \
#     --sub-rtsp  rtsp://192.168.1.103:554/live/ch00_1 \
#     --onvif-port 8899 --onvif-profile PROFILE_000 \
#     --width 2304 --height 2592 --fps 15 \
#     --detect-model yolo11:640 \
#     --remove-v380decoder
set -eu

NVR_USER=${SUDO_USER:-axioo}
STREAM=cctv
MAIN_RTSP=""
SUB_RTSP=""
ONVIF_PORT=""
ONVIF_USER=""
ONVIF_PASS=""
ONVIF_PROFILE=""
WIDTH=""
HEIGHT=""
FPS=15
CODEC=h264
PTZ=1
DETECT_ON_SUB=1
THRESHOLD=0.25
INTERVAL=1
DETECT_MODEL=""
REMOVE_V380=0
DB=/var/lib/lightnvr/data/database/lightnvr.db
LIGHTNVR_URL="http://localhost:9001/api/v1/detect"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --user) NVR_USER=$2; shift 2 ;;
        --stream) STREAM=$2; shift 2 ;;
        --main-rtsp) MAIN_RTSP=$2; shift 2 ;;
        --sub-rtsp) SUB_RTSP=$2; shift 2 ;;
        --onvif-port) ONVIF_PORT=$2; shift 2 ;;
        --onvif-user) ONVIF_USER=$2; shift 2 ;;
        --onvif-pass) ONVIF_PASS=$2; shift 2 ;;
        --onvif-profile) ONVIF_PROFILE=$2; shift 2 ;;
        --width) WIDTH=$2; shift 2 ;;
        --height) HEIGHT=$2; shift 2 ;;
        --fps) FPS=$2; shift 2 ;;
        --codec) CODEC=$2; shift 2 ;;
        --ptz) PTZ=$2; shift 2 ;;
        --threshold) THRESHOLD=$2; shift 2 ;;
        --interval) INTERVAL=$2; shift 2 ;;
        --detect-model) DETECT_MODEL=$2; shift 2 ;;
        --no-detection-sub) DETECT_ON_SUB=0; shift ;;
        --remove-v380decoder) REMOVE_V380=1; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -n "$MAIN_RTSP" ] || die "--main-rtsp is required"
[ -f "$DB" ] || die "LightNVR database not found: $DB"
[ -n "$ONVIF_PORT" ] || die "--onvif-port is required for ONVIF/PTZ"
[ -n "$WIDTH" ] && [ -n "$HEIGHT" ] || die "--width and --height are required"
id "$NVR_USER" >/dev/null 2>&1 || die "no such user: $NVR_USER"

TS=$(date +%Y%m%d%H%M%S)
BK=/root/onvif-camera-$TS
mkdir -p "$BK"
cp -a "$DB" "$BK/lightnvr.db"
if [ -f /etc/lightnvr/lightnvr.ini ]; then cp -a /etc/lightnvr/lightnvr.ini "$BK/lightnvr.ini"; fi
if [ -d /etc/lightnvr/go2rtc ]; then cp -a /etc/lightnvr/go2rtc "$BK/go2rtc"; fi

if [ "$REMOVE_V380" -eq 1 ]; then
    echo "== removing V380Decoder =="
    sv down v380decoder 2>/dev/null || true
    sleep 1
    if [ -d /etc/sv/v380decoder ]; then cp -a /etc/sv/v380decoder "$BK/sv-v380decoder"; fi
    if [ -d "/home/$NVR_USER/v380decoder" ]; then cp -a "/home/$NVR_USER/v380decoder" "$BK/home-v380decoder"; fi
    rm -f /etc/service/v380decoder
    rm -rf /etc/sv/v380decoder
    rm -rf "/home/$NVR_USER/v380decoder"
    pkill -f V380Decoder 2>/dev/null || true
    sleep 1
fi

echo "== stopping LightNVR to update stream =="
sv down lightnvr 2>/dev/null || true
sleep 2

echo "== updating stream '$STREAM' =="
STREAM="$STREAM" MAIN_RTSP="$MAIN_RTSP" SUB_RTSP="$SUB_RTSP" ONVIF_PORT="$ONVIF_PORT" \
ONVIF_USER="$ONVIF_USER" ONVIF_PASS="$ONVIF_PASS" ONVIF_PROFILE="$ONVIF_PROFILE" \
WIDTH="$WIDTH" HEIGHT="$HEIGHT" FPS="$FPS" CODEC="$CODEC" PTZ="$PTZ" \
DETECT_ON_SUB="$DETECT_ON_SUB" THRESHOLD="$THRESHOLD" INTERVAL="$INTERVAL" \
DB="$DB" LIGHTNVR_URL="$LIGHTNVR_URL" python3 - <<'PY'
import os, sqlite3, subprocess, uuid
e = os.environ
db = e['DB']
stream = e['STREAM']
main_url = e['MAIN_RTSP']
sub_url = e['SUB_RTSP']
detect_url = f"rtsp://127.0.0.1:8554/{stream}_sub" if (sub_url and e['DETECT_ON_SUB'] == '1') else ''
cap = int(subprocess.check_output(
    "df -m /var/lib/lightnvr | awk 'NR==2 {printf \"%d\", $2 * 0.85}'", shell=True))
con = sqlite3.connect(db); cur = con.cursor()
exists = cur.execute("select 1 from streams where name=?", (stream,)).fetchone()
if exists:
    cur.execute("""update streams set
        url=?, sub_stream_url=?, width=?, height=?, fps=?, codec=?,
        record=1, record_audio=1, segment_duration=30,
        detection_based_recording=1, detection_model='api-detection',
        detection_api_url=?, detection_threshold=?, detection_interval=?,
        detection_url=?, pre_detection_buffer=10, post_detection_buffer=30,
        detection_object_filter='none', detection_object_filter_list='',
        is_onvif=1, onvif_port=?, onvif_username=?, onvif_password=?,
        onvif_profile=?, ptz_enabled=?, backchannel_enabled=0,
        go2rtc_source_override='', max_storage_mb=?, retention_days=-1
        where name=?""",
        (main_url, sub_url, int(e['WIDTH']), int(e['HEIGHT']), int(e['FPS']), e['CODEC'],
         e['LIGHTNVR_URL'], float(e['THRESHOLD']), int(e['INTERVAL']), detect_url,
         int(e['ONVIF_PORT']), e['ONVIF_USER'], e['ONVIF_PASS'], e['ONVIF_PROFILE'],
         int(e['PTZ']), cap, stream))
else:
    cur.execute("""insert into streams
      (name, url, sub_stream_url, enabled, streaming_enabled, width, height, fps, codec,
       priority, record, segment_duration, detection_based_recording, detection_model,
       detection_api_url, detection_threshold, detection_interval, detection_url,
       pre_detection_buffer, post_detection_buffer, detection_object_filter,
       detection_object_filter_list, is_onvif, onvif_port, onvif_username, onvif_password,
       onvif_profile, ptz_enabled, backchannel_enabled, record_audio, go2rtc_source_override,
       retention_days, max_storage_mb, tags, camera_uuid)
      values (?, ?, ?, 1, 1, ?, ?, ?, ?, 5, 1, 30, 1, 'api-detection',
              ?, ?, ?, ?, 10, 30, 'none', '', 1, ?, ?, ?, ?, ?, 0, 1, '', -1, ?, ?, ?)""",
        (stream, main_url, sub_url, int(e['WIDTH']), int(e['HEIGHT']), int(e['FPS']),
         e['CODEC'], e['LIGHTNVR_URL'], float(e['THRESHOLD']), int(e['INTERVAL']),
         detect_url, int(e['ONVIF_PORT']), e['ONVIF_USER'], e['ONVIF_PASS'],
         e['ONVIF_PROFILE'], int(e['PTZ']), cap, stream, str(uuid.uuid4())))
con.commit()
for r in cur.execute("select name,url,sub_stream_url,detection_url,width,height,fps,"
                     "detection_threshold,detection_interval,is_onvif,onvif_port,"
                     "onvif_profile,ptz_enabled,max_storage_mb from streams where name=?",
                     (stream,)):
    print('   STREAM', r)
con.close()
PY

if [ -n "$DETECT_MODEL" ]; then
    echo "== setting detectd model $DETECT_MODEL =="
    if [ -f /etc/sv/detectd/run ]; then cp -a /etc/sv/detectd/run "$BK/detectd.run"; fi
    cat > /etc/sv/detectd/run <<EOF
#!/bin/sh
exec 2>&1
cd /home/$NVR_USER/objdet
export GOMP_SPINCOUNT=0
export DETECTD_MODEL=$DETECT_MODEL
exec chpst -u $NVR_USER /usr/bin/python3 detectd.py
EOF
    chmod 755 /etc/sv/detectd/run
    sv down detectd 2>/dev/null || true
    sleep 1
    pkill -u "$NVR_USER" -f nanodet_worker 2>/dev/null || true
    sv up detectd 2>/dev/null || true
fi

echo "== starting LightNVR =="
sv up lightnvr
sleep 6
sv status lightnvr || true
echo "== generated go2rtc streams =="
sed -n '/^streams:/,$p' /etc/lightnvr/go2rtc/go2rtc.yaml 2>/dev/null || true
echo "== recent LightNVR log =="
tail -12 /var/log/lightnvr/current 2>/dev/null || true
echo "backup: $BK"
