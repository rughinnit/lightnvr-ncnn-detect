# Findings

Operational results from running this detector against two legacy laptops
(axioo T6400, Toshiba U5600) with LightNVR and a V380 camera. Each entry is
something that was measured, not inferred, with the evidence that established it.

## 1. V380Decoder aborts in a loop when the ONVIF multicast join fails

```
aborts in 24 h:  12,134   (~512 per hour, one every ~7 s)
exit:            code=killed, status=6/ABRT
stack:           UdpClient.JoinMulticastGroup -> OnvifDiscovery.Start() -> Main
```

`--enable-onvif` joins 239.255.255.250 at startup. .NET selects the interface
from the default route. On a host where the camera LAN is wired and the default
route is WiFi, a WiFi outage makes that join throw, and the exception is
unhandled: the process aborts, systemd restarts it after five seconds, and it
aborts again. The RTSP server then exists only a few seconds at a time and the
camera appears to disconnect continuously.

The trigger was measured directly. All 27,060 aborts belonged to a single boot
(9 Dec 13:28 to 11 Dec 18:21), and the loop stopped the second the WiFi device
reached CONNECTED_GLOBAL:

```
09 Dec 13:28:58   first abort
11 Dec 18:21:02   NetworkManager: wlx...: activated, CONNECTED_GLOBAL
11 Dec 18:21:01   last abort
11 Dec 18:21:06   restart joins successfully, zero aborts afterwards
```

Because the wired interface is `never-default`, a WiFi outage leaves the host
with no default route, so `JoinMulticastGroup` throws. The camera then becomes
unreachable whenever WiFi is down, even though the camera is on the wired LAN
and does not use WiFi at all.

Fix, in order of preference:

```sh
# correct: make multicast follow the camera interface, WiFi independent
ip route add 239.0.0.0/8 dev enp0s4
# acceptable fallback if PTZ is not wanted
sed -i 's/--enable-onvif //' /etc/systemd/system/v380decoder.service
```

Dropping the flag removes the symptom but leaves the node dependent on WiFi for
a service it should not need, so it is the second choice, not the first.

The same exception appears at boot when the unit starts before DHCP has given
the camera interface an address. There the fix is ordering, not routing:
`Wants=network-online.target` and `After=network-online.target`.

The antiX node now pins `239.0.0.0/8 dev eth0` from `/etc/sv/eth0-camera/run`
and starts `v380decoder` only after the camera MAC is present. It also runs
with a default route via `eth0` (`default via 192.168.1.1 dev eth0`); the
decoder stayed up for hours with no aborts in that state, confirming the
multicast route is what protects it, not the absence of a default route.

## 2. Snapshot failures when the ffmpeg binary is missing

```
[ERROR] Failed to fetch snapshot from go2rtc (HTTP 500, size: 51)
[INFO]  go2rtc snapshot unavailable, falling back to frame decode
```

go2rtc produces `/api/frame.jpeg` by running an external `ffmpeg`. Where that
binary is absent the body is literally `exec: "ffmpeg": executable file not
found in $PATH` and every detection cycle fails the snapshot, 156 of 157 cycles
measured. LightNVR then reuses a frame from its own decoder, so detection keeps
working; the cost is two log lines per cycle and broken thumbnails.

Verified after installing it: snapshot 200, 74875 bytes, a real 1280x720 JPEG, and
the next three minutes logged 70 detection cycles with zero failures and zero
fallbacks. The fallback was working before, it was simply the wrong path to be on. The fallback is otherwise
attractive: it is the already-decoded frame, with no subprocess and no 30 s
go2rtc cache staleness.

## 3. In LightNVR 0.50, detection only runs when recording-on-detection is on

```c
stream_state.c:213   state->features.detection_enabled = config->detection_based_recording;
```

With `detection_model = api-detection` but `detection_based_recording = 0`, the
service logs `Total active detection streams: 0` and never posts a frame. On
0.41 detection ran independently of recording, so a stream migrated from 0.41
needs that flag set explicitly.

## 4. LightNVR does not filter detections by confidence

The threshold is sent to the detector as a query parameter and nothing else:

```c
api_detection.c:207   "...confidence_threshold=%.2f..."
api_detection.c:720   filter by zones -> filter by class -> store
```

Anything the detector returns is stored, minus zone and class filtering. A
detector that reports everything down to 1 % therefore writes 1 % rows into the
database, which then appear in live view and playback. The detector has to
enforce the threshold; the per-stream value is still the setting that decides it.

## 5. Age-based retention can delete far more than expected

A `retention_days = 7` rule removed roughly 105 GB (125 GB -> 20 GB) in a single
sweep, leaving about one day of clips. The pressure path is not gentle:

```c
storage_manager.c:584   } while (count == MAX_RECORDINGS_PER_STREAM && freed < to_free);
```

It frees a computed amount in batches. The size-cap path deletes only enough to
return under the cap, which at steady state is one or two clips per cycle. A
policy expressed as "keep free space above N GB" is therefore best emulated with
`max_storage_mb` set to `disk - non_recording_usage - N`, with `min_free_pct`
left as the emergency brake.

## 6. V360 Pro cameras are cloud-locked

Measured on one unit:

| Probe | Result |
| --- | --- |
| ICMP | replies |
| TCP 1-65535 | 0 open |
| SSDP 1900 | no reply |
| mDNS 5353 | no reply |
| WS-Discovery 3702 | no reply |
| V380 protocol discovery | nothing |

The app still works because the camera dials out to the vendor relay and the
phone meets it there. Nothing accepts inbound connections, so the device cannot
feed a local NVR and no decoder can help. The related V380 units do expose RTSP
through `V380Decoder` and behave normally.

Follow-up (finding 30): zero inbound TCP ports remains true, but the camera does
answer its proprietary PPCS protocol on UDP 32108 on the LAN, and a native
PPCS-to-RTSP decoder can bridge it without the cloud or phone app. The failure
above was specific to V380-protocol decoders.

## 7. Throughput on these CPUs

| Model | T6400 2.0 GHz | U5600 1.33 GHz |
| --- | --- | --- |
| YOLO11n 640 | 700-990 ms | 580 ms |
| NanoDet-m 320 | 145 ms | 132 ms |

Detection cycle on the T6400 is 2.4-3.0 s: one second of interval, ~0.6-1.0 s of
inference, and the rest is the frame grab. `detection_interval = 0` is not a way
to go faster, because values below 1 fall back to `DEFAULT_DETECTION_INTERVAL`,
which is 5.

## 8. Night frames are dark, not infrared

A saturation measurement on captured night frames gave mean chroma 13 against 28
for a daylight reference, so the stream stays colour in low light; a true IR
frame is near zero. The detector's night errors come from noise and low
brightness rather than from a monochrome domain, and a linear contrast stretch
before inference recovers the same objects from a frame at 22 % brightness.

The mislabels are the practical problem: the same parked car scores `car:0.43-
0.63` in daylight and `bench:0.37-0.67` after dark. A wrong label at high
confidence cannot be removed by any threshold, which is why light on the scene
is the fix that works and threshold tuning is not.

An IR-trained model would address the domain directly, but it is out of scope
here: it needs labelled night frames from this camera, training on hardware this
machine does not have, and a validation set. Night-frame capture is therefore
disabled by default (`DETECTD_CAPTURE_DIR` unset) and no IR model is planned.

## 9. A V380 blacklists the client MAC after repeated failed logins

A camera that accepts TCP on 8800 and then closes the socket without sending a
single byte is rejecting the client, not the password. The decoder reports it as
`[AUTH] failed receive response` and retries forever, and the symptoms imitate a
wrong device id or a wrong password exactly: no error, no rejection frame, no
media.

The cause here was the client, not the credentials. The previous install
crash-looped the decoder against this camera 12,134 times, and the firmware
blacklisted the source interface address. Measured on the same host, same id
`74544845`, same password, same camera address:

| `eth0` MAC | Result |
| --- | --- |
| original `00:90:f5:86:57:30` | connect, zero bytes, socket closed, 341 auth failures |
| `02:11:22:33:44:55` | `[AUTH] success ticket=14052`, `[STREAM] login OK` on the first attempt |

Changing the source IP did not help (`.100` and `.105` both failed), a power
cycle did not help, and the id, username and password were verified identical to
the copy from the working install by hash. The blacklist is keyed on the link
address.

Recovery is to present a locally administered MAC. `install-antix-nvr.sh` does
not set one, because a fresh host has no history with the camera; a rebuilt host
inherits the old NIC and therefore the old blacklist. On antiX the MAC and the
camera subnet belong to a single runit service (`/etc/sv/eth0-camera`) so that
the decoder cannot start against the blacklisted address.

Two related traps on the same interface:

- `dhcpcd` that loses carrier removes the interface (`removing interface`) and
  does not re-attach it when the cable returns, leaving an IPv4LL address. A
  static block did not take effect either; the reliable answer is `dhcpcd
  denyinterfaces eth0` and one runit owner for the interface.
- An address added by hand is `noprefixroute`, so no subnet route appears and the
  camera stays unreachable even though `ip addr` looks correct. The owner service
  must create the route itself.

IPv4LL (a `169.254/16` address, "APIPA") is a separate issue and distinct from
the blacklist: antiX's `dhcpcd` adds it when a link has no DHCP server, and it
appeared alongside the real address throughout the failed attempts without being
the reason for them. Changing the source address to `.105` did not help; changing
the link address did. `noipv4ll` is now set to match Debian's default, and the
camera interface is owned by a service rather than by `dhcpcd`, so it cannot
appear there.


## 10. FAAC returns EOF while draining, and the segment is abandoned

Symptom: roughly half of all recording segments are unplayable. They have video
packets but no `moov` atom, `ffprobe` reports `moov atom not found`, and the
database still marks them `is_complete=1` with an empty `playback_issue`, so
the UI lists them and playback fails.

Cause, from the log:

```
[MP4Writer] Attempting to transcode PCM A-law (G.711 A-law) audio to AAC
[MP4Writer] Failed to transcode audio for cctv: -541478725   (AVERROR_EOF)
[MP4Writer] Failed to record segment (error: -541478725), implementing retry strategy...
```

The FAAC encoder returns EOF while being drained at the end of a segment, and
that is treated as fatal. The retry starts a new file; the aborted one stays on
disk without its index.

Measured over about three hours: 62 segment failures and 62 audio-transcode
failures, exactly one for one, against 57 successes. Every failure was the
audio path; video packets wrote fine, the camera reconnected once all day, and
the disk had 130 GB free.

Fix: never run FAAC. Feed the recorder AAC and let it copy, via the per-stream
go2rtc source override:

```
ffmpeg:rtsp://<id>:<password>@127.0.0.1:8999/live#video=copy#audio=aac
```

`#video=copy` matters: the default `h264:` template re-encodes with libx264.
A single source is a scalar in LightNVR's generator - a YAML list renders as
`"cctv": - ffmpeg:...`, which is invalid. After the change: 0 transcode
attempts, 0 failed segments, and closed segments carry `h264 + aac` and play.
LightNVR 0.50.1 is the current release, so there is no upstream version to
move to.

## 11. Packing layout is slower on SSE2

ncnn's `use_packing_layout` interleaves four channels per pixel so one SIMD
load feeds four multiply-adds. It pays on wide SIMD with FMA; on SSE2 it does
not, and yolo11n's graph crosses packed and unpacked layers often enough that
the conversions dominate.

| Model | packing on | packing off |
| --- | --- | --- |
| yolo11n 640x640, 2 threads | 955.7 ms | 886.2 ms |
| nanodet_m 320x320, 2 threads | 129.1 ms | 122.9 ms |

5-8% for a one-line change, with byte-identical output on six frames. Set to
false in `nanodet_worker.cpp`.

## 12. int8 helps dense convolutions only

Quantised with `ncnn2table` (100 calibration frames) and `ncnn2int8`:

| Model | fp32 | int8 | gain |
| --- | --- | --- | --- |
| yolo11n 640x640 | 886.2 ms | 716.6 ms | 1.24x |
| yolo11n 320x320 | 196.1 ms | 166.0 ms | 1.18x |
| nanodet_m 320x320 | 122.9 ms | 127.0 ms | none |

yolo11n is dense-convolution dominated; nanodet_m is depthwise-dominated, and
depthwise convolution has no int8 GEMM to exploit. A quantised model also
requires the int8 forward path: running the int8 param/bin with
`use_int8_inference=false` segfaults, because the weights are 1 byte with
`int8_scale_term` and the fp32 kernels cannot consume them.

Accuracy caveat: at the live gate int8 shifted confidences enough to lose the
only true detection in the sample, so it was not adopted without a retuned
threshold.

## 13. Measure at the live aspect ratio, not square

The camera is 1280x720, so the worker letterboxes to 640x384, not 640x640.
Square benchmarks overstate the cost by the pixel count:

| Geometry | yolo11n fp32 |
| --- | --- |
| 640x640 | 947.8 ms |
| 640x384 (live) | 542.3 ms |

1.77x. Every comparison that matters has to be run at the geometry the worker
actually feeds, otherwise the numbers describe a different workload.

## 14. A top-down view defeats COCO models, and agreement is not accuracy

This camera is ceiling-mounted looking down at a half-visible white car roof
and a large tree. Over 30 frames of the live scene at threshold 0.30:

| Model | car | plant (tree) | notes |
| --- | --- | --- | --- |
| yolo11n 640 | 0/30 | 0/30 | 11/30 car only at 0.20, plus `tv` boxes |
| nanodet_m 320 | 25/30 | 7/30 | 28/30 and 22/30 at 0.25 |
| yolo26n 640 (ncnn) | - | - | 12 `refrigerator` boxes on the white roof |

YOLO26n's failures were confirmed in PyTorch on the same frames, so they are
the model's behaviour, not a decode bug: a white roof from above reads as
`refrigerator`, and at 0.05 it labelled the scene `refrigerator` on 40/40
frames. Its int8 quantisation collapsed to zero detections at 0.30.

Export limits that made YOLO26 a dead end on ncnn: `dynamic=True` is rejected
for that format, and Ultralytics disables the end2end (NMS-free) head for ncnn
("This export format does not support end2end models"), so only a static
384x640 graph with host-side NMS is possible. Forcing the one-to-one head fails
in `pnnx` on `aten::meshgrid`.

The methodological lesson is the important one: the first accuracy table used
yolo11n as the reference, and yolo11n produced exactly one detection in 100
frames. Agreement with a model that sees nothing is not accuracy - nanodet's
"false positives" were the car and the tree that the reference missed. Any
comparison here needs labels, not an incumbent. Finding 23 revisits the model
choice after a motorcycle crossing was missed at 0.25.

## 15. Detection is a sampler, not every frame

`detection_interval = 1 s` does not mean one sample per second or per frame.
Without a dedicated detection stream the detector runs on the main stream only
on keyframes (the source: `if (is_keyframe && time_since_last_check >= detection_interval)`).
The camera's keyframes are ~2 s apart, so samples arrived every ~2.5-3 s
(median 3.0 s). At 20 fps that is roughly 50 frames between two samples; a
fast-moving object can pass entirely between samples. Continuous recording
writes every frame; detection only sees one frame per cycle. Values of the
interval below 1 fall back to the default of 5.

Setting the stream's `detection_url` to `rtsp://127.0.0.1:8554/cctv` fixes the
cadence without a patch: LightNVR opens a second RTSP consumer and its
detection stream thread decodes continuously, sampling every `detection_interval`
with no keyframe gate. Measured flat **1.0 s** (min 1, max 1) against 3.0 s
before, for +0.1 load and +3 C (0.46 load, 50 C) on this box.

## 16. Detection clips last as long as detections keep arriving

A detection clip is 10 s pre-buffer + while detections continue + 30 s
post-buffer, and every new detection resets the 30 s timer. With nanodet and
no class filter the parked car, the tree and the white wall (`bench`) produced
detections every few seconds, so the timer never expired: 39 clips ran longer
than 30 minutes (15.75 GB), the longest 6 h 58 m. Those files are valid
`h264 + aac`, not corrupt - one uninterrupted event while something stayed
detected.

## 17. Annotation-only mode: detection without detection clips

`detection_based_recording = 0` stops detection entirely (measured: 0 detector
calls in 35 s, `Total active detection streams: 0`). To keep detection and not
write separate clips, the unified detection thread has an annotation-only mode:
if continuous recording is active when the thread starts, it annotates the
continuous recording and writes no `detection_*` clips. The startup order is
the trap - at boot the detection thread starts before the continuous recorder
has connected, so `annotation_only=false` and clips resume until a stream
refresh restarts the thread. A runit hook (`/etc/sv/detect-annotate`) that
posts `/api/streams/cctv/refresh` 30 s after each LightNVR start keeps the mode
after reboots.

## 18. The stream API takes detection_threshold as a percentage

`PUT /api/streams/cctv {"detection_threshold": 0.25}` stores `0.0025`, which
clamps to 0.01 and makes the detector return ~300 raw boxes per frame. The API
unit is percent: `25` stores `0.250` and the detector is called with
`thr=0.25`. `GET /api/streams` returns 25; the SQLite value is the fraction.
The same convention applies when writing the row directly: 0.25 in the DB, 25
through the API.

## 19. V380Decoder has no two-way audio

The ONVIF media capabilities list no audio and no backchannel, the RTSP
DESCRIBE answer is `a=recvonly` with h264 and PCMA audio only, and the decoder
API exposes PTZ, light, image and siren but no voice send. LightNVR can set
`backchannel_enabled = 1` and appends `#backchannel=1` to RTSP sources, but the
V380Decoder cannot receive it, and the recording source is an `ffmpeg:`
transcode which LightNVR does not annotate with backchannel parameters at all.
The phone app is the only talkback path for this camera.

## 20. Storage quota is per stream, and the first fit is the one that counts

`max_storage_mb` is the per-stream quota; `auto_delete_oldest = true` removes
the oldest files once it is reached. This node runs at 127427 MB (85% of the
149915 MB disk) with the global 30-day retention and 90-day detection
retention. Before the quota change (70%, 104940 MB) the library was filling at
11-15 GB/day, mostly from the long detection clips described in 16; with
annotation-only clips gone, the disk is dominated by the 30 s continuous
segments.

## 21. A segment can stall forever waiting for a keyframe

On 2026-12-19 04:41:11 the continuous recorder rotated into a new segment; 30 s
later it logged `Wall-clock duration limit of 30 seconds reached, waiting for
next key frame` and never found one. The writer wrote about eight minutes (78
MB) and then sat silent while LightNVR kept reporting `Recording state for
stream cctv: 1 (active)` - "active" only means the thread is alive, not that
anything is being written. Detection was unaffected all night (it samples
go2rtc snapshots, which kept working). At 09:20 the stream reconnected after
detection packet timeouts; the writer received packets with an out-of-range
audio DTS (`Audio DTS value exceeds MP4 format limit: 3664328471`,
`Error writing audio frame: -22`), disabled audio for that segment, refreshed
the RTSP input - and still never started another segment. Recording stayed
dead for 11 hours until `sv restart lightnvr` at 15:49: it finalized the stuck
file (78 MB, 16782 s of playable video, no decode errors) and new 30 s segments
started immediately. Five seconds' worth of keyframes in the healthy stream: 10
I-frames in a 20 s sample.

Guard: `/etc/sv/record-watchdog` runs every 60 s; if `streams.record = 1` and
the newest `recording_*.mp4` has not been written for more than 180 s it
restarts lightnvr (at most once per 10 minutes) and logs why. The
`detect-annotate` service then re-enters annotation-only mode by itself. This
would have caught the 04:41 stall by 04:45 instead of 11 hours later.

## 22. Playback hides all but the last 20 detections

`GET /api/detection/results/:stream?start=&end=` (what the timeline playback
overlay calls once per recording) was capped at `MAX_DETECTIONS = 20` rows,
newest first (`ORDER BY timestamp DESC LIMIT 20`). With detection at 1 Hz and
2-3 labels per sample a 31 s segment holds ~66-81 rows, so the overlay only
received the final ~9 seconds and the rest of the segment showed no boxes.
Before the 1 Hz change a segment held <= 20 rows and the cap went unnoticed.

Fixed by building LightNVR 0.51.1 from source with `docs/patches/lightnvr-0.51.1-unbounded-detections.patch`:
`MAX_DETECTIONS` raised to 200 for live queries, and playback queries (explicit
start/end range) read into a heap array grown with `realloc` with no cap.
Measured after install: a 31 s segment returned 81 of 81 rows covering +0 to
+31 s; a 300 s window returned 592 of 592 rows (120 KB JSON).

Official LightNVR 0.51.2+ replaces this local patch with
`[detection] playback_limit` in `/etc/lightnvr/lightnvr.ini` (default 200;
`0` means unlimited rows for bounded start/end playback queries; live queries
keep the 20-row cap). On Toshiba it is set to `0`.

## 23. A 1.5 s motorcycle crossing: model comparison and two-model deployment

Between 18:27:10 and 18:27:25 on 2026-12-19 the database held only four
detections: `car` 0.28, `boat` 0.28, `boat` 0.28, `car` 0.25. No motorcycle or
person was recorded. Re-extracting the two covering segments at 4 fps showed a
motorbike with rider crossing right to left from 18:27:13.0 to about 14.5
(camera OSD 21:45:37-39; the camera clock is 3 h 18 min ahead of the host).
The bike is visible for roughly 1.5 s, heavily motion-blurred, lit by a blown
headlight, and half-hidden by the tree on entry. At 1 Hz the sampler gets only
one or two frames of such an event, so the model has to score the blurred
entrance and middle frames above the 0.25 gate.

Candidate models were scored on the 0.25 s frames `d_017`..`d_024`
(18:27:13.00-14.75) at threshold 0.25. For the bike, the best label and score
found on any of those frames:

| Model (COCO) | bike label / score | person | car (foreground roof) | plant (tree) | verdict |
| --- | --- | --- | --- | --- | --- |
| nanodet_m 320 (old) | motorcycle 0.13 at 0.10 only | 0.19 at 0.10 only | not on event frames | 4/21 at 0.25 | missed the event |
| nanodet_m 352 | none | 0.25 (13.75) | - | - | no bike |
| nanodet_m 416 | **motorcycle 0.26** (14.00) | **0.29** (13.75) | 1/21 at 0.25 day | 0.29-0.36 (14.25-14.50) | catches event, weak car |
| nanodet_m 448..640 | none at 0.25 | 0.26-0.31 (13.75) | - | - | no bike except at 416 |
| yolo11n 640 (ncnn) | truck 0.14, car 0.13 | 0.22 (13.75) | - | - | no motorcycle |
| yolo11n 960 (ncnn) | boat/car 0.09-0.11 | 0.33 (13.75) | - | - | no motorcycle |
| yolo11n 640/960 (PyTorch) | truck 0.15 | 0.23 / 0.36 | - | - | no motorcycle |
| yolo11s 640/960 (PyTorch) | car 0.25 (14.25) | 0.27 | - | - | no motorcycle |
| yolo11m 640 (PyTorch) | truck 0.19 | 0.28 | - | - | no motorcycle |
| yolov8n / yolov8s (PyTorch) | truck 0.29 | 0.11 / 0.19 | - | - | no motorcycle |
| yolo26n / yolo26s (PyTorch, ncnn) | car 0.18-0.19 | 0.20 | - | - | no motorcycle, int8 collapses |
| nanodet-plus-m-1.5x_416 | car 0.32 (14.50) | none | 0.25-0.32 | 0.13-0.22 | no bike/person; rejected |
| nanodet-plus-m_416 (official) | truck 0.29, boat 0.35 | **0.39** (13.75) | **0.27-0.31**, 5/5 day | **0.26-0.29** | strong car/plant/person, labels bike truck |

Only `nanodet_m` at 416 emits `motorcycle` at the 0.25 gate, and only
`nanodet-plus-m_416` (upstream NanoDet-Plus-m, 416, COCO mAP 30.4) reliably
emits the foreground `car` (0.34-0.42 on four daytime frames where
`nanodet_m` at 416 found 0/5 at 0.25 and 1/21 across the evening set) and
`potted plant`. Neither alone has all four labels, so `detectd.py` now runs
both models per request (`DETECTD_MODEL=nanodet:416,nanodet_plus:416`), one
OpenMP thread each in parallel, and merges same-label boxes above IoU 0.5
(higher confidence wins). The worker gained a `nanodet_plus` decoder for the
official combined-head graph: input `data`, output `output` of shape
112 x anchors (80 sigmoided class scores + 4 x 8 DFL bins), strides
8/16/32/64. `fetch-models.sh` downloads the upstream
`nanodet-plus-m_416_ncnn.zip` and verifies zip and extracted sha256.

Merged detections at 0.25 across the 18:27 event frames (host worker, `d_017`
.. `d_024`):

| local time | merged detections >= 0.25 |
| --- | --- |
| 13.00 | car 0.27 (foreground), boat 0.26 |
| 13.25 | potted plant 0.27 (tree), boat 0.31-0.33 |
| 13.50 | car 0.31 (foreground), boat 0.26 |
| 13.75 | person 0.39, 0.34, 0.29, 0.26; car 0.29, 0.28, 0.27 |
| 14.00 | motorcycle 0.26, car 0.30 (foreground), boat 0.35 |
| 14.25 | potted plant 0.29, truck 0.29, 0.25 (bike), boat 0.34, car 0.26 |
| 14.50 | potted plant 0.36, car 0.28, 0.28 (foreground), boat 0.40, 0.30 |

The live HTTP API on the extracted frames returned the same labels:
`d_020` -> person 0.39/0.34/0.29/0.26 + car 0.29/0.28/0.27; `d_021` ->
motorcycle 0.26 + car 0.30 + boat 0.35; `d_022` -> truck 0.29 + potted plant
0.29; `d_023` -> potted plant 0.36 + car 0.28/0.28. So all four labels
(motorcycle, person, car, potted plant) are emitted above 0.25 in the window,
and the foreground car is detected on 6 of the 7 crossing frames.
Superseded for deployment by finding 25: the 416 pair produced too many false
labels on the empty 20:44 scene, and the three-pass `nanodet_m` setup replaced
it while keeping this crossing detected.

Live cost after deploying: ~510 ms per request (0.50-0.56 s in the detectd
log), median cadence 1.0 s. The periodic ~2 s gap every ~35 samples in the
sampler log predates this change: 13 of 535 intervals were above 1.5 s with
the single 320 model (13:10-13:19) against 6 of 235 with the pair
(13:24-13:28). Load is ~1.2 and SoC 55-62 C (was 150 ms per request, load ~0.5
and 55 C with the single model). The detection stream thread is blocked for
the inference time each second; continuous 30 s recording is unaffected and
the annotation-only mode stays active (zero `detection_*.mp4` clips written).

## 24. OpenMP spin-wait burns 4-5x CPU on back-to-back requests

While benchmarking the pair on the Core 2 Duo, the same `nanodet_worker`
binary took 150-180 ms per request when spawned alone but 0.9-1.0 s CPU per
request (measured from `/proc/<pid>/stat` utime+stime) in a tight request loop,
with load climbing to 3+. The difference was libgomp's idle thread spinning:
after a parallel region the worker threads spin waiting for the next one, and
with a second process running on the two cores they steal time from the main
thread. `GOMP_SPINCOUNT=0` (or `OMP_WAIT_POLICY=PASSIVE`) in the worker's
environment brought every request to 0.18-0.21 CPU-s and ~200 ms wall even
back to back; the live detectd latency stayed at 500-560 ms for the pair.
`/etc/sv/detectd/run` exports `GOMP_SPINCOUNT=0` and the installer does the
same.

## 25. An empty 20:44 road must show only car and plant, not boat and truck

At 20:44 on 2026-12-19 the road gate was open and the scene held only the
parked car roof (bottom-left) and the tree (right). Extraction of 29 frames at
2 s intervals across 20:44:00-20:44:56 plus a per-frame difference scan from
20:43:47 to 20:45:19 found no moving object. The deployed 416 pair still wrote
205 detections in that minute (API response for 20:44:00-20:44:59): `boat`
110, `truck` 54, `potted plant` 22, `person` 6, `car` 6, `umbrella` 4,
`bench` 2, `surfboard` 1. The stream has `detection_object_filter = none` and
`filter_classes` empty; no class filter is used or wanted.

The clean combination is three passes of the same `nanodet_m` graph at
different scales/preprocessing, each with one thread and run concurrently:

| Pass | Input behaviour | Role | Evidence |
| --- | --- | --- | --- |
| `nanodet:320@0.26` | auto contrast stretch when luma < 60 | `car` | 29/29 frames, one car 0.27-0.49; the only stray `boat` 0.255 on the left wall at 20:44:36 drops at the 0.26 floor |
| `nanodet_raw:360` | no contrast stretch | `potted plant` | 29/29 frames, only `potted plant` at 0.25 (35 boxes, lower branch box nested) |
| `nanodet_raw:447@0.27` | no contrast stretch | `motorcycle` / `person` on the 18:27 crossing | on 20:44: only `potted plant` (30 boxes), raw-frame `umbrella`/`boat` 0.25-0.26 dropped; on 18:27 `d_020`: `motorcycle` 0.35, `person` 0.32, `potted plant` 0.32 (+ bench 0.31) |

`nanodet_raw` is the same decoder/preprocessing as `nanodet` without
`stretch_contrast`. `detectd.py` accepts `<kind>[:size][@min_conf]` specs and
merges same-label boxes when IoU > 0.5 or the smaller box is >80% contained in
the stronger one, which removes the nested lower-branch `potted plant` box.
`nanodet_plus` support remains for optional experiments but is not in the
deployed spec.

Verification through the live HTTP API on the 29 frames from 20:44: every
frame returns exactly `car` + `potted plant`, one box each (car 0.27-0.49,
plant 0.30-0.43), for example `f_00` -> car 0.46 + potted plant 0.42,
`f_40` -> potted plant 0.30 + car 0.27. On the 18:27 frames the same API
returns `d_020` -> motorcycle 0.35 + person 0.32 + potted plant 0.32 + bench
0.31, `d_021` -> car 0.36, `d_022` -> potted plant 0.32 + donut 0.31. No
LightNVR class filter was added; the fixes are resolution/preprocessing,
sub-0.25 confidence floors on two passes, and duplicate containment merge.

Live cost: normal requests stay ~486-544 ms per detection with median 1.01 s
between samples, SoC ~62 C; zero detection clips in the last 10 min and
annotation-only mode stays active. Scope note: after ~23:45 a white metal
fence was closed across the road; on that changed scene the three passes again
label fence bars as `airplane`/`sink`/`bench`, which is outside the 20:44
frames described here.

## 26. Fine-tuned 4-class YOLO11n replaces the scene-tuned NanoDet passes

After the 20:44 and closed-fence findings the camera node was switched to a
small model fine-tuned on this camera's own frames, so the output classes are
only the four the scene needs: `car`, `potted plant`, `motorcycle`, `person`.
No runtime class filter is configured; the model head itself has 4 classes.

Dataset (314 frames, extracted from recordings 2026-12-12..20):
- 98 static frames at 3 h intervals plus targeted dusk/storm/night and the
  fence period (gate open and closed),
- 143 frames around 11 daytime motorcycle events (5 fps, -1.2..+1.2 s),
- 41 frames around daytime people (yard, fence open/closed),
- 32 dense frames from the 2026-12-19 18:27 night crossing (15 fps).
Labels were bootstrapped with pretrained teachers and spot-checked in preview
sheets: RT-DETR-l at 480 for car/person/motorcycle (non-foreground `car`
hypotheses on the night crossing were relabelled `motorcycle`, at most one bike
and one rider per event frame; one ambiguous frame skipped), host `nanodet_raw`
360/447 for the whole-tree `potted plant` box, and a geometry check for the
foreground car (the car is absent in some frames, so no fixed template box was
used). Split 257 train / 56 val; the 18:27 peak (`ev_14..21`), two daytime moto
events, 7 person frames and 12% of static frames were held out. Raw frames were not published; only the weights of model `v380-cctv` are on the
Hugging Face Hub (`rughinnit/v380-cctv`, weights `v380-cctv.ncnn.param` /
`v380-cctv.ncnn.bin`, sha256 in `MANIFEST.md`).

Training: Ultralytics YOLO11n from `yolo11n.pt` on a Colab Tesla T4, 416 px,
150 epochs (patience 45, stopped at 140), batch 16, flips disabled for the fixed
view, mosaic/scale/HSV kept. Best validation mAP50 **0.867**, mAP50-95
**0.661**. Exported to ncnn at 416x256; the export includes the decode graph:
`out0` is `(anchors, 8)` = cx, cy, w, h, score0..3 in letterboxed pixels, with
host-side NMS. `nanodet_worker` gained the `yolo11_cam` decoder for that layout;
`detectd.py` runs one worker with 2 OpenMP threads.

Measured on the target box and held-out frames:
- 20:44 frames (29): every frame returns exactly `car` + `potted plant`, one
  box each (car ~0.97, plant 0.81-0.91 through the model; host worker eval
  showed the same label sets).
- 18:27 event: `d_018` -> car 0.97, motorcycle 0.91, plant 0.85, person 0.57;
  `d_019` -> car 0.97, plant 0.88, motorcycle 0.86; `d_020` -> car 0.96,
  motorcycle 0.87, plant 0.81; `d_021` -> car 0.96, motorcycle 0.86, plant
  0.71, person 0.38; `d_022` -> person 0.92, car 0.89, plant 0.85. On all 32
  dense event frames the worker found motorcycle 16 and person 5.
- Fence frames (6): only car + potted plant. Full static folder (98): car 48,
  potted plant 94, person 2 (both real people frames; no motorcycle); person
  folder 41 frames: person 31, car 41, plant 41; moto folder 143: motorcycle
  115, person 114, plant 130, car 52 (vs 116/133 labels).
- Live cost: ~350 ms per request (345-366 ms in the log) with 1.0 s cadence,
  down from ~510 ms for the three NanoDet passes. After the parked car left
  the yard the live frame correctly reports only `potted plant`. SoC was
  about 67 C in warm daytime sun.

The old three-pass NanoDet setup remains in `detectd.py` as a fallback option;
the deployed service uses `DETECTD_MODEL=v380-cctv:416` (model `v380-cctv`;
worker decoder alias `yolo11_cam`).

## 27. Expanded 11-class v380-cctv model

The 4-class model could not report the closed sliding fence, the dog seen at
2026-12-19 16:47:56-16:48:02, the white cat behind the fence at 2026-12-14
23:17, or passing trucks/buses/bicycles/birds, and its rider labels were
missing on several 18:27 night crossing frames. The deployed model was retrained
with 11 classes in this order: `car, potted plant, motorcycle, person, fence,
truck, bus, bicycle, dog, cat, bird`.

Dataset: 500 train / 104 val images.
- Camera frames: the original 257/56 split plus 4 verified dog frames, 1 cat
  frame, 3 extra verified moto/car frames, and fence labels added to 179 closed
  gate frames (day/night, person/moto/static) with 172 open-gate frames left
  unlabeled for fence.
- Rider labels on the 18:27 night crossing (frames ev_07..ev_24) rebuilt
  consistently: motorcycle box retained and a rider `person` box derived above
  the motorcycle for every frame; previously 10 frames lacked `person` and 2
  exit frames lacked `motorcycle`.
- Hard negatives for squatting/crouching people: 26 frames from the 14:14 and
  14:16 events on 2026-12-20 where a crouching man near the tree or a squatting
  man at the top ridge had been labeled `motorcycle` by the previous version;
  these frames carry `person` boxes for both people and no `motorcycle` label.
  Five held-out frames from the same events (14:14:15, 14:14:22, 14:14:55,
  14:16:30, 14:16:55) are kept out of training for acceptance checks.
- Generic classes: 25 COCO128 images plus 180 COCO train2017 and 48 COCO
  val2017 images (30 train / 8 val per new class, all mapped classes labeled),
  and 4 pickup/box-pickup reference photos added to train with `truck` boxes.

Training: YOLO11n from `yolo11n.pt`, imgsz 416, batch 16, flips disabled,
416x256 ncnn export including the decode graph. The final continuation run
started from the previous 11-class checkpoint on the combined dataset with
AdamW (lr0 0.0002, cosine, 70 epochs, mosaic off for the last 12, best
checkpoint selected by val fitness). On the clean 104-image mixed val set the
final checkpoint reaches mAP50 0.629 / mAP50-95 0.466 overall (camera `fence`
AP50 1.0, `potted plant` 0.98, `motorcycle` 0.87; generic classes trained on
small COCO subsets score lower on the mixed val set, so targeted checks below
were used for acceptance).

Worker changes:
- `cam_class_names` holds all 11 labels and the decoder already reads N from
  the output tensor (`4+N` rows).
- `v380-cctv` input is letterboxed into the fixed 416x256 shape the export
  embeds; other aspect ratios previously produced an invalid decode.
- The night contrast stretch is skipped for `v380-cctv` because the model is
  trained on unmodified frames (with stretch the night cat score dropped below
  threshold; without it the cat returns 0.92).

Acceptance checks on the antiX host:
- 20:44 open gate: `car` + `potted plant` only, no `fence`.
- 351 camera frames: 179/179 closed-fence frames detect `fence`; 0/172
  open-gate frames detect `fence`; 0 false detections of the six new classes
  on camera frames; four dog frames return `dog` 0.84-0.96; the night cat frame
  returns `cat` 0.94, `fence` 0.96, `potted plant` 0.89.
- Held-out squatting/crouching-person frames: 14:14:22 -> car 0.97, plant 0.95,
  person 0.91 and no motorcycle; 14:14:55 -> car 0.97, plant 0.94, person 0.91
  + 0.88, no motorcycle; 14:16:30 -> car 0.97, plant 0.95, woman person 0.86,
  squatting man person 0.85, no motorcycle or dog.
- 18:27 crossing: ev_15 -> motorcycle 0.91, person 0.87; ev_19 -> motorcycle
  0.89, person 0.78; ev_22 -> motorcycle 0.89, person 0.78; ev_23 ->
  motorcycle 0.88, person 0.82.
- Pickup and box-pickup references: `truck` 0.96-0.98.
- Generic photo checks through ncnn at 416x256: bus 0.97, bicycle 0.94
  (plus the dog in the same frame 0.93), bird 0.95, dog 0.95, truck 0.56 in
  one mixed photo. The 4:3 cat photo scores cat 0.86 in PyTorch at 416 square
  but is missed by the fixed 416x256 ncnn letterbox; the actual 16:9 camera cat
  frame returns cat 0.94 in ncnn.
- Live: ~330-380 ms per request (occasional 600-800 ms), 1.0 s cadence kept;
  live frames during the check returned only `car` + `potted plant`.

Model files on the node are `models/v380-cctv.ncnn.param` and `.bin`; the
previous model files and worker are kept as `*.bak.<timestamp>`. Weights are
published on `rughinnit/v380-cctv`; hashes are in `MANIFEST.md` and
`fetch-models.sh`.

## 28. Native ONVIF/RTSP dual-lens camera replaces V380Decoder on Toshiba

The second node (`t210-antix`, Toshiba, LightNVR 0.50.1) got a macro-video-soft
IPCamera at `192.168.1.103` with native RTSP/ONVIF and no V380Decoder. The unit
contains two lenses (one fixed, one PTZ) but exposes one combined video source:
RTSP main `192.168.1.103:554/live/ch00_0` is 2304x2592 at 15 fps H264+AAC, and
sub `/live/ch00_1` is 640x720 at 15 fps; each frame is two 16:9 views stacked
vertically. ONVIF runs on TCP 8899 with standard service paths
(`/onvif/device_service`, `/onvif/media_service`, `/onvif/ptz_service`, ...),
two profiles (`PROFILE_000` main, `PROFILE_001` sub) and no authentication on
the camera LAN. The old V380 camera/decoder was removed.

LightNVR configuration via `configure-onvif-camera.sh`: stream `cctv` uses the
main RTSP URL for 30 s continuous recording with audio, `sub_stream_url` uses
the sub RTSP URL, and `detection_url = rtsp://127.0.0.1:8554/cctv_sub` keeps
detection at 1 Hz on the smaller combined stream while recording stays full
resolution. The generated go2rtc config contains `cctv` and `cctv_sub`.
Verified: 30 s segment H264 2304x2592 + AAC 8 kHz mono, UI 200. The repo's
`v380-cctv:416` model was tried first but gave one car box plus false bus/truck
on the stacked frame; the node runs generic YOLO11n at 640 (`yolo11:640`),
which detects the car in both camera halves (0.92/0.90) at ~680-750 ms per sub
frame. Retrain on the new camera for final classes.

Toshiba's RTC resets the clock to 2009 at boot, so `chrony` runs under runit
(`/etc/sv/chronyd`) with internet from DHCP on eth0.

## 29. Live view on the dual-lens camera: go2rtc fails, LightNVR native HLS works

With LightNVR 0.51.3 on Toshiba, go2rtc could connect to the camera's RTSP
streams but no browser consumed video from them:

- WebRTC signaling and ICE succeeded (state `connected`), but the received
  video track stayed `muted=true`, `readyState=0`, and the UI retried until it
  gave up. Audio was not requested.
- go2rtc HLS (`/go2rtc/api/stream.m3u8`) returned a playlist and
  `hls/playlist.m3u8`, then `hls/init.mp4` / `hls/segment.m4s` returned 404
  (`[hls] can't get init` / `can't get segment` in go2rtc.log).
- MSE opened `/go2rtc/api/ws?src=cctv` and closed immediately.
- The camera emits H264 High profile, level 5.1 (`yuvj420p`) on the main stream
  and High level 3.1 on the sub stream. ONVIF `GetVideoEncoderConfigurations`
  reports Main for both; an accepted `SetVideoEncoderConfiguration` asking for
  Baseline (`GovLength=30`) is reported as Baseline by ONVIF, but ffprobe still
  shows High level 5.1 on the wire.
- go2rtc's WebRTC source fallback (`ffmpeg:<stream>#video=h264`) is only added
  when LightNVR's registered codec is not `h264`; forcing the DB codec to
  `unknown` made LightNVR re-detect `h264` and drop the fallback again.

Fix: use LightNVR's own ffmpeg-based HLS writer instead of go2rtc for live
view. `fix-liveview-native-hls.sh` sets `[go2rtc] force_native_hls = true` and
`[web] webrtc_disabled = true` in `/etc/lightnvr/lightnvr.ini` and restarts
LightNVR. The UI then requests `/hls/cctv/index.m3u8` (hls.js, badge
`Fallback: HLS`); the HLS context opens the camera RTSP directly and serves
MPEG-TS segments. Measured in headless Chrome: `videoWidth=2304`,
`videoHeight=2592`, `readyState=4`, `paused=false`, `currentTime` advancing
(12.81 -> 14.82 s over 2 s), and a screenshot showed both stacked views with
the live detection overlay. Note that in this native-HLS path the UI always
uses the main stream URL for tiles, so the sub stream is used for detection
rather than preview.

The same startup race from finding 17 also applies here: at 17:15:02 the
detection thread started with `annotation_only=true`, but the continuous
recording writer was registered only after the 5 s go2rtc settle wait, so the
17:15:03 detection trigger created a duplicate `detection_*` clip that grew for
374 s (19 MB). POST `/api/streams/cctv/refresh` stopped that clip and restarted
the thread after the writer was up; no further detection clips were created.
`install-detection-guards.sh` installs the persistent `detect-annotate` runit
service (refreshes 30 s after each new LightNVR PID, using the API key in
`/etc/lightnvr/detect-annotate.key`, mode 600) and the `record-watchdog` service
from finding 21. A refresh briefly interrupts the continuous RTSP consumer; on
Toshiba the recorder reconnected after 4 s and continued a new 30 s segment.

Sub stream take: the sub stream is the same two stacked 16:9 views at
640x720, not an independent second feed; keep it enabled for 1 Hz detection
and low-resolution consumers, and record from the main stream.

## 30. V360 Pro / FH8616 over local PPCS UDP 32108 into LightNVR

The second Toshiba camera is a V360 Pro / FH8616 unit at `192.168.1.103`
(MAC `8c:bd:37:8a:9b:89`; DHCP has repeatedly swapped it between `.102`,
`.103`, and `.104`, while the dual-lens Toshiba camera is currently at
`192.168.1.102`). The router has no IP-MAC binding and neither camera can be
set to a static IP, so `install-camera-ip-guard.sh` installs
`/etc/sv/camera-ip-guard` to map the two MACs to their current IPs from
`ip neigh show dev eth0` and rewrite the decoder config and LightNVR stream
after two matching observations (~30 s). A full TCP scan of the camera
still shows zero open ports, no HTTP/RTSP/ONVIF, and ping replies, which is why
the V380Decoder path could not work. The app works offline because it uses the
proprietary PPCS protocol on the LAN; `rughinnit/v360-FH8616-ppcs2rtsp-decoder`
release `v0.2.0` implements that LAN handshake natively.

Deployed pieces:

- Binary `/opt/v360-rtsp/v360_rtsp_native` from the `v0.2.0` Linux x86_64
  release, SHA-256 verified (`d5011477...e561`), no Rust toolchain installed on
  the host (the earlier apt attempt was aborted before installation). `v0.2.0`
  adds the native ONVIF server (Device/Media/PTZ/Imaging + WS-Discovery) and
  full light controls; the previous `v0.1.2` binary is backed up at
  `/root/v360-v020-20261230230153/v360_rtsp_native.v0.1.2`.
- Config `/etc/v360-rtsp/v360_rtsp.json` (mode 600, owner `toshiba`) with the
  camera PPCS settings and `host=127.0.0.1`, `port=8556`, `path=/v360`,
  `http_port=8080`, `onvif_port=8000`, `onvif_ip=127.0.0.1`, `audio=true`. Port
  8554 is already go2rtc, and binding the decoder RTSP to loopback avoids
  exposing its unauthenticated stream. The decoder's HTTP API (8080), ONVIF
  HTTP (8000), and WS-Discovery UDP 3702 are restricted to loopback by the
  nftables `lightnvr_portguard` table; ONVIF advertises `profile_main`.
- Runit service `/etc/sv/v360-rtsp` (log dir `/var/log/v360-rtsp`).
- Decoder output measured with ffprobe: H264 Main 1280x720 @ 15 fps plus
  `pcm_alaw` 8000 Hz mono; `/api/status` shows about 15 fps and 0.38-0.44 Mbps.
- LightNVR stream `v360` uses `go2rtc_source_override =
  ffmpeg:rtsp://127.0.0.1:8556/v360#video=copy#audio=aac`, so go2rtc copies
  video and transcodes PCMA to AAC (one ffmpeg process, about 5% CPU); recording
  30 s segments verified as H264 Main 1280x720 + AAC LC 8000 Hz mono. Detection
  runs on the same stream every 5 s; `cctv` stays at 1 s to keep load near 2.0
  on the two-core U5600.
- Live-view control: stream row has `is_onvif=1`, `onvif_port=8000`,
  `onvif_profile=profile_main`, `ptz_enabled=1`, `ptz_has_home=1`. LightNVR
  discovers `http://127.0.0.1:8000/onvif/ptz_service`; `GET
  /api/streams/v360/ptz/capabilities` reports pan/tilt, continuous/absolute/
  relative moves and home; `POST /api/streams/v360/ptz/move` (`pan=0.15`) and
  `POST /api/streams/v360/ptz/stop` return 200. ONVIF `GetProfiles`
  (`profile_main`), `GetStreamUri` (`rtsp://127.0.0.1:8556/v360`), `GetStatus`,
  `GetNodes`, `GetServices`, and `GetImagingSettings` all answer 200. The v360
  live tile now has the PTZ toggle; physical motor motion was not visually
  confirmed.
- Detection improvement (2026-12-30): inspection of 12 h of detections showed
  generic YOLO11n false positives on the stacked/night views: `cctv` stored
  17,916 `bus` (avg 0.41), 4,105 `train` (avg 0.33), 3,925 `person` (avg 0.35,
  mostly 0.03x0.06 boxes near the top edge), while `v360` stored 3 full-frame
  `bench` boxes. Set both streams to `detection_threshold=0.5` and
  `detection_object_filter='include'` on
  `person,car,motorcycle,bicycle,truck,dog,cat` (backup
  `/root/detection-tune-20261230232134`). Verified after restart: LightNVR logs
  `Object filtering (include): 2 detections -> 1` while detectd returns raw
  `car` + `bus`; newly stored rows are only the parked `car` at 0.68-0.78, with
  no `bus`, `train`, `person`, or `bench` rows.
- Guard update: `detect-annotate` refreshes every enabled stream with
  `record=1` and `detection_based_recording=1` (cctv and v360), and
  `record-watchdog` checks each stream's newest `recording_*.mp4`. Refreshing
  the override stream restarts go2rtc briefly because its source is
  YAML-defined; recordings resume after a few seconds.
- Live UI verified in headless Chrome with both streams: cctv 2304x2592 and
  v360 1280x720, both `readyState=4`, `paused=false`, advancing `currentTime`,
  screenshot shows both tiles. The current v360 scene is night-vision (grey)
  and returns no COCO detections, but requests reach detectd every 5 s.
- Timeline sync fix (2026-12-31): timeline playback showed detection boxes
  shifted from the recorded main-stream image (for example the 10:55:13
  person crossing had no person box at that timestamp). The sub and main
  streams measured within ~1 s of each other in live snapshots, but detection
  was reading the sub stream while recording read the main stream. Removed
  `sub_stream_url` and `detection_url` from the `cctv` stream so go2rtc no
  longer pulls `/live/ch00_1` and detection samples the main stream keyframes;
  new cadence is about 3 s (camera GOP 2 s) and timeline overlay uses the same
  main stream as recording.
