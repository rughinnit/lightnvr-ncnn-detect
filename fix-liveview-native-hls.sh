#!/bin/sh
# Switch LightNVR live view to its own HLS writer for cameras whose H264
# stream go2rtc cannot forward (WebRTC track stays muted with no frames,
# go2rtc HLS init/segment 404, MSE websocket closes immediately).
#
# Sets [go2rtc] force_native_hls = true and [web] webrtc_disabled = true in
# /etc/lightnvr/lightnvr.ini, backs the ini up under /root, and restarts the
# lightnvr runit service. Verified on Toshiba (t210-antix) with LightNVR 0.51.3
# and the stacked dual-lens ONVIF camera at 192.168.1.103.
set -eu

INI=/etc/lightnvr/lightnvr.ini
[ "$(id -u)" -eq 0 ] || { echo "error: run with sudo" >&2; exit 1; }
[ -f "$INI" ] || { echo "error: missing $INI" >&2; exit 1; }

TS=$(date +%Y%m%d%H%M%S)
BK=/root/liveview-native-hls-$TS
mkdir -p "$BK"
cp -a "$INI" "$BK/lightnvr.ini"

python3 - "$INI" <<'PY'
import io, re, sys
p = sys.argv[1]
s = io.open(p, encoding='utf-8').read()

def set_key(s, section, key, val):
    pat = re.compile(r'(?ms)^\[' + re.escape(section) + r'\]\s*\n(.*?)(?=^\[|\Z)')
    m = pat.search(s)
    if not m:
        return s.rstrip('\n') + f'\n\n[{section}]\n{key} = {val}\n'
    block = m.group(0)
    if re.search(r'(?m)^' + re.escape(key) + r'\s*=', block):
        block2 = re.sub(r'(?m)^' + re.escape(key) + r'\s*=.*$', f'{key} = {val}', block)
    else:
        block2 = block.rstrip('\n') + f'\n{key} = {val}\n'
    return s[:m.start()] + block2 + s[m.end():]

s = set_key(s, 'go2rtc', 'force_native_hls', 'true')
s = set_key(s, 'web', 'webrtc_disabled', 'true')
io.open(p, 'w', encoding='utf-8').write(s)
print('updated', p)
PY

if sv status /etc/service/lightnvr >/dev/null 2>&1; then
    sv restart /etc/service/lightnvr
else
    sv restart lightnvr
fi
sleep 4
sv status /etc/service/lightnvr 2>/dev/null || sv status lightnvr
grep -E '^(force_native_hls|webrtc_disabled) = ' "$INI"
echo "backup: $BK/lightnvr.ini"
echo "Live view now uses /hls/<stream>/index.m3u8 (LightNVR ffmpeg HLS writer)."
