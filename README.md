# ncnn detector for LightNVR

A light-object-detect compatible detection API for [LightNVR](https://github.com/opensensor/lightNVR),
running on a 2008 Intel Core 2 Duo with SSE2 only. No AVX, no GPU, no Python
machine-learning stack: ncnn compiled from source, a persistent C++ worker, and
a small stdlib HTTP service.

LightNVR's `api` detection engine posts one JPEG per detection interval to
`POST /api/v1/detect` and expects normalized detections back. That is the whole
contract; this repository implements it.

## Why not a normal detector stack

The CPU has no AVX, so prebuilt PyTorch and ONNX Runtime wheels crash with
`Illegal instruction`. ncnn builds cleanly for SSE2, uses about 40 MB of RAM for
NanoDet-m, and needs no Python packages at runtime.

## Layout

| Path | Purpose |
| --- | --- |
| `build.sh` | clones ncnn at the pinned commit, builds it SSE2-only, compiles the worker and the benchmark |
| `fetch-models.sh` | downloads the models (NanoDet-m, NanoDet-Plus-m-416, YOLO11n, v380-cctv) and test image, verifies sha256 |
| `configure-onvif-camera.sh` | configures LightNVR for a native ONVIF/RTSP camera (main + sub streams, audio, ONVIF/PTZ), optionally removes V380Decoder |
| `configure-v360-ppcs-camera.sh` | deploys the native V360/FH8616 PPCS-to-RTSP decoder release (with ONVIF/PTZ) and adds the LightNVR stream (audio transcoded to AAC through go2rtc) |
| `fix-liveview-native-hls.sh` | switches LightNVR live view to its own HLS writer (`force_native_hls`, `webrtc_disabled`) when go2rtc cannot forward the camera H264 |
| `install-camera-ip-guard.sh` | installs a runit guard that follows the two camera MAC addresses and repairs V360 decoder / LightNVR URLs after DHCP lease swaps |
| `install-detection-guards.sh` | installs runit guards that restore annotation-only detection after each LightNVR start and restart LightNVR if continuous recording stalls |
| `nanodet_worker.cpp` | persistent worker: one JPEG per stdin line, one JSON line out (letterbox, DFL/NMS decode); supports `nanodet`, `nanodet_raw`, `nanodet_plus`, `yolo11` and the fine-tuned 11-class `v380-cctv` graph |
| `detectd.py` | HTTP service on 127.0.0.1:9001: multipart parsing, class filter, worker supervision, multi-model merge |
| `bench_det.cpp` | forward-pass timing harness |
| `detectd.service` | systemd unit |
| `apply-nvr-hardening.sh` | one-shot: retention cap, loopback-only ports, YOLO11n switch, hidepid |
| `MANIFEST.md` | exact versions, hashes, and every measured number |
| `docs/FINDINGS.md` | operational defects found in the field, with evidence and fixes |

## Quick start

```sh
./build.sh
./fetch-models.sh
python3 detectd.py          # YOLO11n at 640 (default)
DETECTD_MODEL=v380-cctv:416 python3 detectd.py
```

For a camera with native RTSP and ONVIF (no V380Decoder), use
`configure-onvif-camera.sh` after the services are installed; it points
LightNVR at the camera main/sub streams and removes the decoder service. On a
stacked dual-lens camera whose H264 go2rtc cannot forward, follow it with
`fix-liveview-native-hls.sh` (live view then uses LightNVR's own HLS writer; see
finding 29) and `install-detection-guards.sh` (annotation-only guard after
reboot). A V360 Pro / FH8616 camera that only speaks PPCS over UDP 32108 can
be added with `configure-v360-ppcs-camera.sh`, which installs the
`rughinnit/v360-FH8616-ppcs2rtsp-decoder` release binary and wires the LightNVR
stream to go2rtc with AAC audio (finding 30).

`DETECTD_MODEL` takes one model or a comma-separated list of
`<kind>[:size][@min_conf]` specs (`v380-cctv`, `nanodet`, `nanodet_raw`,
`nanodet_plus`, `yolo11`; `yolo11_cam` is kept as an alias of `v380-cctv`).
With several models each gets one OpenMP thread and they run concurrently;
same-label boxes that overlap (>0.5 IoU) or nest inside a stronger box are
merged before the response. The deployed node runs `v380-cctv:416`: a
fine-tuned YOLO11n with 11 classes (`car`, `potted plant`, `motorcycle`,
`person`, `fence`, `truck`, `bus`, `bicycle`, `dog`, `cat`, `bird`), trained on
camera frames plus COCO examples for the new classes (finding 27; weights on the
Hugging Face Hub `rughinnit/v380-cctv`). The earlier three-pass `nanodet_m`
setup (`nanodet:320@0.26`, `nanodet_raw:360`, `nanodet_raw:447@0.27`) remains
available as a fallback and is documented in findings 23-25.

```sh
curl -s http://127.0.0.1:9001/health
curl -s -F "file=@images/bus.jpg" \
  "http://127.0.0.1:9001/api/v1/detect?confidence_threshold=0.5"
```

Install as a service:

```sh
sudo cp detectd.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now detectd
```

## LightNVR wiring

In `/etc/lightnvr/lightnvr.ini`:

```ini
[api_detection]
url = http://localhost:9001/api/v1/detect
backend = onnx
```

Then select `API Detection (light-object-detect)` as the detection model on the
stream. `backend=onnx` is passed through and ignored here; this service only has
the ncnn backend. `filter_classes` and `confidence_threshold` are honoured.

Detection-triggered recording and MQTT events are LightNVR's job; this service
only answers "what is in this frame".

## Request and response

```http
POST /api/v1/detect?confidence_threshold=0.5&filter_classes=person
Content-Type: multipart/form-data; boundary=...

--...
Content-Disposition: form-data; name="file"; filename="frame.jpg"
Content-Type: image/jpeg

<jpeg bytes>
--...--
```

```json
{"detections": [
  {"label": "person", "confidence": 0.7864,
   "x_min": 0.06486, "y_min": 0.36686,
   "x_max": 0.26800, "y_max": 0.82926}
]}
```

Coordinates are normalized 0-1 against the submitted frame. Base64 JSON bodies
are also accepted (`{"data": "..."}`), and `GET /health` returns
`{"status": "ok"}`.

## Performance on the target machine

| Model | Input | FPS |
| --- | --- | --- |
| FastestDet | 352 | 16.8 |
| NanoDet-m | 320 | 6.9 |
| v380-cctv: fine-tuned YOLO11n, 11 classes (deployed single model) | 416x256 | ~2.8 live (~350 ms per request) |
| YOLO11n | 320 | 4.6 |
| YOLO11n | 640 | 1.0 (1.04 s end to end through detectd) |
| MobileNet-SSD int8 | 300 | 4.8 |

With a 1 s detection interval per stream there is plenty of headroom; below
about 150 ms per frame this CPU cannot keep up, so do not set the interval
under 1 s.

Details and the SSE4.1 comparison are in `MANIFEST.md`.

## Host hardening scripts

`install-v380-secret.sh` and `hide-pids.sh` are specific to the machine this was
written on (paths under `/home/axioo`). They move the V380 camera password out
of a world-readable systemd unit into a 600 file, and optionally mount `/proc`
with `hidepid=2` so the password cannot be read back from
`/proc/<pid>/cmdline`. Adjust paths before reuse elsewhere.

## Licence

MIT, see [LICENSE](LICENSE).

Dependencies keep their own terms: ncnn is BSD-3-Clause, NanoDet is Apache-2.0
and LightNVR is GPL-3.0. This code talks to LightNVR over HTTP and does not
link against it, so LightNVR's licence does not extend to this repository.

