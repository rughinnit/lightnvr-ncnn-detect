# axioo-m7x0s ??? antiX migration

Everything needed to rebuild this node on antiX (runit), matching t210-antix.

## Hardware

| | |
| --- | --- |
| Host | axioo-m7x0s |
| CPU | Intel Core 2 Duo T6400, 2.0 GHz, 2 threads, SSE4.1, no AVX |
| RAM | 1845 MB |
| OS now | Debian GNU/Linux 13 (trixie), systemd |
| OS target | antiX on Debian 13, runit |

## Network

| Interface | Address | Role |
| --- | --- | --- |
| enp0s4 / eth0 (wired) | 192.168.1.100/24, fixed | camera LAN; optional default route via `--gateway` |
| wlx0025d3971097 / wlan0 (wifi) | 192.168.0.202/24 | internet + SSH when present |

### Wired internet on eth0

The default install stays camera-only (no default route, no DNS). Passing
`--gateway` and `--dns` to `install-antix-nvr.sh` gives `eth0-camera` a default
route via that gateway and writes `/etc/resolv.conf.head`; the service loop
reasserts the route every 20 s, so it survives interface flaps without DHCP.
The default install leaves `eth0` camera-only (`GATEWAY=""`), so it never
installs a default route. On the axioo host internet is carried by `wlan0`
(`default via 192.168.0.1 dev wlan0`), with `/etc/resolv.conf.head` set to
`nameserver 192.168.0.1` and `1.1.1.1`. `eth0-camera` reasserts only the
camera subnet route and `239.0.0.0/8 dev eth0`, so ONVIF multicast stays on
the wired interface even while Wi-Fi owns the default route. Passing
`--gateway` and `--dns` still supports a wired uplink when Wi-Fi is absent.
Route repair on 2026-12-31 backed up the old unit and resolver files under
`/root/axioo-net-fix-20261231185822`.

### Deployment target: wired only

The camera interface is the deployment. WiFi is a repair convenience -- it
exists to install packages and to reach the box while the camera LAN has no
route out. The finished node is expected to run with `eth0` as its only link:
no default route, no DNS, no NTP, UI reached from the camera LAN at
`http://192.168.1.100:3000`.

This was measured, not assumed. With `wlan0` down and no default route present:

| Check | Result |
| --- | --- |
| Web UI on `192.168.1.100:3000` | 200 for every 10 s sample over 60 s |
| Camera `192.168.1.102:8800` | open throughout |
| Detection cycles | +17 over 60 s, no reconnects |
| Recording | 4 new clips during the same minute |

Two consequences worth planning for:

- No NTP. The clock is the laptop RTC. Recordings are timestamped from it, so
  drift shows up in filenames and in the UI. Check `date` after a week offline.
- `apt` and the installer need internet. Do package work while WiFi is present
  or before the box leaves the bench.

Cold boot was verified, not assumed. After `reboot`, with no intervention:

| Check | Result |
| --- | --- |
| runit services | all seven up 74 s after boot |
| `eth0` | `192.168.1.100/24`, MAC `02:11:22:33:44:55`, no APIPA |
| Decoder | `login OK` 19 s after boot, zero auth failures |
| Stream row | `ptz=1 detection=1 thr=0.3 interval=1` survived |
| Pipeline | detection cycling, clips written, UI 200 on `.1.100:3000` |

The ordering that makes this work is in the service files rather than in
`runit`: `eth0-camera` waits for `/sys/class/net/eth0` to exist before setting
the MAC, and `v380decoder` waits for that MAC before starting. Neither depends
on being started in a particular order.

### Boot straight into the node

The box is an appliance, so GRUB does not wait at a menu:

```
# /etc/default/grub
GRUB_TIMEOUT=0
GRUB_TIMEOUT_STYLE=hidden
GRUB_RECORDFAIL_TIMEOUT=0
GRUB_DISABLE_OS_PROBER=true
```

`GRUB_RECORDFAIL_TIMEOUT` matters: after an unclean shutdown Debian otherwise
shows the menu for 30 s, which is exactly when an unattended power cycle must
not stop. `GRUB_DISABLE_OS_PROBER` also matters, because `30_os-prober`
rewrites a zero timeout to 10 whenever it finds a second OS. Only one OS is
installed here, and the menu can still be forced with **Shift** during boot.

To apply by hand: `grub-mkconfig -o /boot/grub/grub.cfg`. The installer's step
8b does this and prints the resulting `set timeout` lines.

### IPv4LL is not the cause of a silent login failure

antiX's `dhcpcd.conf` leaves IPv4LL enabled, so an interface with no DHCP
server gets a `169.254/16` address; Debian's default config disables it
(`noipv4ll`). That difference is real and is now set on both sides, but it did
**not** cause the camera failures: the same host failed from `.100` and from
`.105`, and succeeded on the first attempt when only the MAC changed, with the
address unchanged. Link-local addressing only ever affected which source
address was used on the camera segment.

On antiX there is no NetworkManager config to migrate; the same rule is needed:
the wired interface must never become the default route, or internet traffic goes
to the camera gateway and dies.

The wired interface has a second requirement: the camera's firmware blacklists
the client MAC after repeated failed logins, and the previous install produced
12,134 of them. A rebuilt host on the same NIC therefore cannot log in at all,
which looks exactly like a wrong password. See finding 9 in
`docs/FINDINGS.md`. Pin a locally administered MAC and let one service own the
interface:

```
# /etc/dhcpcd.conf
denyinterfaces eth0
```

```
# /etc/sv/eth0-camera/run  (runit, owns MAC + address + camera subnet route)
MAC=02:11:22:33:44:55
ADDR=192.168.1.100
ip link set eth0 address "$MAC"
ip addr add "$ADDR/24" dev eth0
ip route replace 192.168.1.0/24 dev eth0 src "$ADDR"
ip route replace 239.0.0.0/8 dev eth0
```

Keep `nogateway` in mind: no default route may be installed on this interface.

## Camera

| | |
| --- | --- |
| Model | V380 |
| IP | 192.168.1.102 (port 8800) |
| Device id / username | 74544845 |
| Password | see `v380.env` in this bundle (V380_PASSWORD) |
| RTSP output | `rtsp://127.0.0.1:8999/live`, Basic auth, realm "V380 Authentication" |

Decoder command (from the unit):

```
/home/axioo/v380decoder/V380Decoder \
  --id 74544845 --username 74544845 --password "$V380_PASSWORD" \
  --ip 192.168.1.102 --debug --enable-onvif --enable-api \
  --secure --output rtsp --rtsp-port 8999
```

Password stored in `/etc/v380decoder/v380.env` (mode 600 root), referenced with
`EnvironmentFile=` and `${V380_PASSWORD}`. **The file must be one LF line** ??? a
stray CR broke a script once.

### Known bug: ONVIF multicast abort

`--enable-onvif` joins 239.255.255.250 at startup. .NET picks the interface from
the default route, which here is WiFi. When that join fails the exception is
unhandled and the process aborts; systemd restarts it after 5 s, so it loops
every ~7 s and the camera appears disconnected. Observed 12,134 aborts in 24 h.

Measured trigger: the loop ran for the entire duration of a WiFi outage
(9 Dec 13:28 to 11 Dec 18:21, 27,060 aborts) and stopped when NetworkManager
reported the WiFi activated. With the wired interface `never-default`, a WiFi
outage means no default route, so the join fails.

Preferred fix:

```
ip route add 239.0.0.0/8 dev enp0s4     # multicast follows the camera LAN
```

Falling back to removing `--enable-onvif` also stops it, at the cost of PTZ.
A default route on the wired interface is safe as long as this multicast route
is present; with `default via 192.168.1.1 dev eth0`, both .NET's default
interface choice and the explicit multicast route use `eth0`.

## LightNVR

| | |
| --- | --- |
| Version now | 0.51.3, official trixie amd64 `.deb`, runit service |
| Source | https://github.com/opensensor/lightNVR |
| Web UI | port **3000** (8080 is the camera's ONVIF/API) |
| Config | `/etc/lightnvr/lightnvr.ini` |
| go2rtc | 127.0.0.1:1984 (base path /go2rtc), RTSP 127.0.0.1:8554, WebRTC :8555 |
| DB | `/var/lib/lightnvr/data/database/lightnvr.db`, dir 700, file 600 |

Stream settings that matter:

```
name                 porch
url                  rtsp://74544845:<password>@127.0.0.1:8999/live
is_onvif             1, port 8080, credentials = camera credentials
detection_model      api-detection
detection_api_url    http://localhost:9001/api/v1/detect
detection_threshold  0.15   (worker no longer applies its own floor)
detection_interval   1
detection_object_filter  none
retention_days       -1     (age rule off)
max_storage_mb       120832 (118 GB cap, oldest deleted first)
segment_duration     30
```

go2rtc/WebRTC settings:

```
[go2rtc]
webrtc_enabled = true
webrtc_listen_port = 8555
external_ip = 192.168.1.100     # must be filled, or WebRTC has no candidate
stun_enabled = false            # no internet on the camera LAN
turn_enabled = false
```

### Version difference to remember

**0.50 requires `detection_based_recording = 1` for detection to run at all**
(`stream_state.c` sets `features.detection_enabled` from it). On 0.41 detection
ran independently. The antiX install of 0.50.1 needs that flag set.

Also on 0.50: LightNVR does **not** filter detections by confidence itself ??? it
passes `confidence_threshold` in the URL and stores what the detector returns.
The worker must apply the threshold, which it does.

`0.51.3` is the newest upstream release with a trixie package. The `v0.52.0`
release requires FFmpeg 9 (`libavcodec63`), which Debian 13 trixie (FFmpeg
7.1) does not provide, and ships only a `sid_amd64` package for amd64.
`[detection] playback_limit = 0` replaces the local 0.51.1 unbounded-detections
patch; bounded playback queries return every row while live queries keep the
20-row cap.

## Detection service

| | |
| --- | --- |
| Path | `/home/axioo/objdet` |
| Worker | `nanodet_worker` (ncnn, SSE2-only build) |
| Model | **v380-cctv** - fine-tuned YOLO11n, 11 classes (`car`, `potted plant`, `motorcycle`, `person`, `fence`, `truck`, `bus`, `bicycle`, `dog`, `cat`, `bird`), ncnn export at 416x256 (`DETECTD_MODEL=v380-cctv:416`; files `models/v380-cctv.ncnn.param` / `.bin`) |
| API | `detectd.py` on 127.0.0.1:9001, light-object-detect contract |
| Threads | one worker, 2 OpenMP threads (`DETECTD_THREADS` default for a single model) |
| Measured | **~330-380 ms** per request live (occasional 600-690 ms under load), median 1.0 s cadence kept |

The fine-tuned model replaces the three-pass NanoDet tuning (findings 23-25).
Training summary (finding 27): 500 train / 104 val images from this camera's
recordings plus COCO examples for the new classes. Camera classes keep the
previous 4-class behavior; the added classes are fence, truck, bus, bicycle,
dog, cat and bird. On the 351 camera frames in the dataset: 179 closed-fence
frames all detect `fence`, 172 open frames have no `fence` detection and no
false detections of the new classes; the night cat frame returns `cat` 0.94
with `fence` 0.96; the four dog frames return `dog` 0.84-0.96; the 18:27
motorbike crossing returns `motorcycle` + rider `person` on the previously
missed frames (ev_15, ev_19, ev_22, ev_23). Squatting/crouching people return
`person`, not `motorcycle` (held-out 14:14:22 and 14:16:30 frames).
Pickup and box-pickup reference photos return `truck` 0.96-0.98. The 11-class
ncnn weights are published on the Hugging Face Hub (`rughinnit/v380-cctv`,
weights only, no frames) and fetched with sha256 by `fetch-models.sh`.

`detectd.py` still accepts a comma-separated list of `<kind>[:size][@min_conf]`
specs; `nanodet_worker` also keeps the `nanodet`, `nanodet_raw`, `nanodet_plus`
and `yolo11` decoders for fallback experiments. The `v380-cctv` kind (alias
`yolo11_cam`) decodes the exported graph whose `out0` is `(anchors, 4+N)` in
letterboxed pixels: `cx, cy, w, h` plus N class scores; the worker applies
class-agnostic NMS at 0.45. For `v380-cctv` the worker letterboxes into the
fixed 416x256 input shape the export expects and skips the night contrast
stretch because the model was trained on unmodified frames.
`detection_object_filter` is `none`; the model itself has all eleven classes.

`GOMP_SPINCOUNT=0` is set in `/etc/sv/detectd/run`; without it idle libgomp
threads spun against the worker on the two-core T6400 (finding 24).

Earlier single-model comparison from the initial bring-up (threshold 0.30;
superseded by the fine-tuned camera model):

| Model | car | plant (tree) |
| --- | --- | --- |
| yolo11n 640 | 0/30 (11/30 only at 0.20) | 0/30 |
| nanodet_m 320 | 25/30 | 7/30 |
| nanodet_m 320 at 0.25 | 28/30 | 22/30 |

`detection_object_filter` is `none`; no runtime class filter is applied.

Build note: `use_packing_layout = false` in `nanodet_worker.cpp`. ncnn's packed
layout is 5-8% slower on SSE2 (955.7 vs 886.2 ms at 640x640), because the graph
crosses packed and unpacked layers and the conversions cost more than the SIMD
gain.

### Settings as deployed

| Setting | Value |
| --- | --- |
| detection_threshold | **0.25** (the stream API takes percent: `PUT 25` stores 0.25) |
| detection_interval | 1 s |
| detection_url | **`rtsp://127.0.0.1:8554/cctv`** - dedicated detection stream, samples every 1.0 s |
| pre / post buffer | 10 s / 30 s |
| detection_object_filter | `none` |
| detection_based_recording | 1 (required for detection to run at all) |
| record (continuous) | 1, 30 s segments |
| max_storage_mb | **127427** = 85% of the 149915 MB disk |
| retention | global 30 d, detection 90 d, `auto_delete_oldest = true` |
| backchannel_enabled | 0, not supported by V380Decoder |

### Detection without separate clips (annotation-only mode)

`detection_based_recording = 0` stops detection completely (measured: 0 detector
calls in 35 s, `Total active detection streams: 0`). To keep detection and stop
the separate `detection_*` clips, the unified detection thread has an
annotation-only mode: **when continuous recording is active at the moment the
thread starts, it annotates the continuous recording and writes no clips** -
`Detection will annotate continuous recordings instead of writing separate
detection clips; clips are only created while continuous recording is stopped`.

Startup race: on a fresh start LightNVR starts the detection thread before the
continuous recorder has actually connected (`annotation_only=false` at boot),
and only then does recording become active. A stream refresh restarts the
thread once recording is live and it enters annotation-only mode. The runit
service `/etc/sv/detect-annotate` automates that: 30 s after each lightnvr
start it POSTs `/api/streams/cctv/refresh` authenticated with the API key in
`/etc/lightnvr/detect-annotate.key` (mode 600, issued by
`POST /api/auth/users/1/api-key`). Verified across an `sv restart lightnvr`:
the log shows `annotation_only=false` at boot, then the refresh and
annotation-only mode, zero detection clips afterwards, detection still running.

### Detection cadence: a sampler, not every frame

Without `detection_url`, detection runs on the main stream and only on
keyframes: `detection_interval = 1` s but the camera's keyframe spacing
(~2 s) makes the actual spacing ~2.5-3 s. That is roughly 50 camera frames
between two samples; a fast event can fall between samples.

Setting the stream's `detection_url` to `rtsp://127.0.0.1:8554/cctv` makes
LightNVR open a second consumer as a dedicated detection stream. Its thread
decodes continuously and samples whenever `detection_interval` has elapsed,
with no keyframe gate: measured **median 1.0 s, min 1, max 1** over 39 gaps,
against 3.0 s before, at +0.1 load and +3 C (load 0.46, 50 C). 1 s is the floor:
`detection_interval` is an integer of seconds and values below 1 fall back to
the default of 5; going faster would need a code change. Continuous recording
still stores every frame at 20 fps; detection looks at one decoded frame per
second.

### Two-way audio is not possible with this decoder

V380Decoder's ONVIF media capabilities expose no audio and no backchannel, its
RTSP DESCRIBE returns `a=recvonly` with h264 and PCMA audio only (no backchannel
track), and its API offers PTZ, light, image and siren - no voice. LightNVR can
set `backchannel_enabled = 1` (it appends `#backchannel=1` to RTSP sources),
but there is nothing on the camera side to receive it, and the recording source
is an `ffmpeg:` transcode that LightNVR does not even annotate with backchannel
parameters. The phone app is the only talkback path on this camera.

### The stream API takes detection_threshold as a percentage

`PUT /api/streams/cctv {"detection_threshold": 0.25}` stores `0.0025`, which
clamps to 0.01 and floods the detector (~300 raw detections per frame). The
correct value is `25`: it stores 0.250 and the detector is called with
`thr=0.25`. `GET /api/streams` returns 25 as well. In the SQLite row and the
configuration the unit is the fraction 0.25.

## Recording: audio must arrive as AAC

The camera's audio is 8 kHz mono G.711. LightNVR transcodes PCM to AAC with
FAAC for MP4, and that encoder returns `AVERROR_EOF` while draining at the end
of a segment (`Failed to transcode audio ... -541478725`). LightNVR treats it
as a failed segment, retries into a new file, and leaves the aborted MP4 with
no `moov` atom - unplayable, yet still marked `is_complete=1` in the database.
Measured before the fix: 62 segment failures, each exactly paired with an audio
transcode failure, against 57 successes in about three hours.

The fix is to never let FAAC run, by feeding the recorder AAC and letting it
copy. Set the per-stream go2rtc source override:

```
ffmpeg:rtsp://<id>:<password>@127.0.0.1:8999/live#video=copy#audio=aac
```

`#video=copy` is essential: the default `h264:` template re-encodes with
libx264, which this CPU cannot afford. A single source is a scalar in
LightNVR's generator; writing a YAML list produces invalid syntax
(`"cctv": - ffmpeg:...`). The installer sets this field on the stream row.

Verified after the change: 0 transcode attempts, 0 failed segments, and every
closed segment carries `h264 + aac` and plays.

## Host hardening applied

- `/etc/systemd/system/v380decoder.service` mode 600, no password inside
- `/etc/v380decoder/v380.env` mode 600 root
- LightNVR DB `600` inside a `700` directory
- nftables: `table inet lightnvr_portguard` drops tcp 8999/8080 unless `iifname lo`
- `/proc` mounted `hidepid=2` via fstab
- SSH: key auth only

## On antiX: what changes

| systemd | runit equivalent |
| --- | --- |
| `.service` unit | `/etc/sv/<name>/run` + symlink in `/etc/service` |
| `systemctl enable` | the symlink |
| `systemctl start/stop` | `sv up/down <name>` |
| journalctl | `/var/log/<name>/current` via svlogd |
| fstab hidepid | same, but remount is `mount -o remount,hidepid=2 /proc` |

Services to create: `eth0-camera`, `lightnvr`, `detectd`, `v380decoder`, `portguard`, `multicast-route`, `detect-annotate`, `record-watchdog`.

`detect-annotate` and `record-watchdog` are host-side guards for issues found on
this build:

- `detect-annotate` re-enters annotation-only detection 30 s after each
  LightNVR start (API key in `/etc/lightnvr/detect-annotate.key`, mode 600).
- `record-watchdog` restarts LightNVR if `streams.record = 1` and the newest
  `recording_*.mp4` has not been written for >180 s (at most once per 10 min).
  On 2026-12-19 the recorder stalled indefinitely on "waiting for next key
  frame" and recording was dead for 11 hours while services reported active;
  see finding 21.

### Passwordless sudo, correctly

A drop-in containing only `axioo ALL=(ALL) NOPASSWD: ALL` does not work on
Debian when the user is in the `sudo` group: `/etc/sudoers` includes
`sudoers.d` *before* `%sudo ALL=(ALL:ALL) ALL`, and sudo applies the last
matching rule, which demands a password. `visudo -c` still reports the file as
valid, so the failure is silent.

```
# /etc/sudoers.d/010-axioo-nopasswd   (mode 0440)
axioo ALL=(ALL) NOPASSWD: ALL
Defaults:axioo !authenticate
```

`!authenticate` is a Default rather than a command rule, so it is independent
of rule order. Verified working on the axioo after that line was added.
The t210-antix node already has all four; copy its `/etc/sv/*` as the template.

## Turnkey installer

`install-antix-nvr.sh` performs the whole restore on an antiX host: packages,
LightNVR from the latest trixie .deb, config edits, the camera interface, the
ncnn build, four runit services, the multicast route, the loopback guard and
hidepid. It is idempotent.

```sh
sudo sh install-antix-nvr.sh --user axioo --iface eth0 --lan-addr 192.168.1.100/24 \
     --cam-id <id> --cam-pass <password> --cam-ip <camera ip>
```

Re-running it must not undo work done in the UI. The stream row is therefore
updated in place, not deleted and re-inserted: deleting it resets PTZ,
detection zones, storage policy, ePTZ and tags, and the ONVIF trigger also
unclaims the camera in the discovery inventory. This went wrong once -- an
operator enabled PTZ in the UI, a later install run recreated the row, and PTZ
came back as `0` with no warning.

PTZ is enabled by default on the stream row (`ptz_enabled = 1`). V380Decoder
advertises `http://www.onvif.org/ver10/ptz/wsdl` even for a fixed camera, where
`GetNodes` reports no movement spaces, `MaximumNumberOfPresets: 0` and
`HomeSupported: false`. The `ptz_max_*` and `ptz_has_home` columns therefore
stay `0`; that is what the device reports, not a missing probe.

## Restore checklist on the new system

1. Install LightNVR from the newest trixie `.deb` (currently 0.51.3) and
   `ffmpeg`. Without ffmpeg go2rtc cannot snapshot and LightNVR logs HTTP 500
   every cycle; detection still works via its internal fallback, but thumbnails
   break.
2. Put the camera password in `/etc/v380decoder/v380.env` (600, single LF line).
3. Create the runit services; camera decoder with `--secure --enable-onvif
   --enable-api`, sourcing `V380_PASSWORD` from the env file (no literal secret
   in `/etc/sv/v380decoder/run`), and keep `ip route add 239.0.0.0/8 dev
   <wired>` or omit `--enable-onvif`.
4. Set LightNVR web port 3000, `[detection] playback_limit = 0`,
   `external_ip`, `stun_enabled = false`.
5. Clone `~/objdet`, run `./build.sh` (SSE2, pinned ncnn commit) and
   `./fetch-models.sh`; the bundle already contains the built binaries and models.
6. Add the stream, set `detection_based_recording = 1`, threshold 0.25 (API: 25),
   interval 1, filter none, retention -1, size cap as desired.
7. Apply the nft guard (tcp 8080/8999 and udp 3702 loopback only) and the
   hidepid fstab line, then `install-detection-guards.sh`.
8. Set the clock: these machines have no NTP on the camera LAN and dead RTCs.

## What is not in the bundle

- Recordings (29 GB under `/var/lib/lightnvr/data/recordings`)
- The ncnn build tree (282 MB; reproducible with `build.sh`)
- Any root-only file, if the bundle was made without sudo

## Credentials summary

| What | Where |
| --- | --- |
| Camera id / username | 74544845 / 74544845 |
| Camera password | `v380.env` (V380_PASSWORD) |
| LightNVR admin | database only; default is admin/admin with forced change |


## axioo state after 2026-12-31 updates

- **Network**: Wi-Fi (`wlan0`) owns the default route (`192.168.0.1`) and DNS;
  `eth0` keeps only `192.168.1.0/24` and `239.0.0.0/8`. Verified internet and
  GitHub reachability from the host.
- **LightNVR**: upgraded from the local 0.51.1 build to the official 0.51.3
  trixie `.deb`; `[detection] playback_limit = 0` added and verified (a 300 s
  playback query returned all 111 stored rows). Backup:
  `/root/axioo-upgrade-20261231190447` (config, DB, go2rtc, services, old
  binary and old V380Decoder directory).
- **V380Decoder**: upgraded to `PyanSofyan/V380Decoder` v1.0.4 `linux-x64`
  (`sha256 2da1ec26666ff91a382986a800bc6ff3b5268bf9233cd946a286151dd7d54232`),
  self-contained with bundled FFmpeg. `/etc/sv/v380decoder/run` now sources
  `/etc/v380decoder/v380.env` instead of embedding the password. Verified
  RTSP H264 1280x720 + PCMA 8 kHz mono, authenticated API/snapshot HTTP 200,
  and zero reconnects after startup.
- **Port guard**: blocks TCP 8080/8999 and UDP 3702 on non-loopback interfaces.
- **Detection guards**: `install-detection-guards.sh` replaced the cctv-only
  scripts with the generalized versions from the repo; `detect-annotate`
  refreshes the recording+detection stream `arsip` and `record-watchdog`
  checks every stream with `record=1`. Continuous recordings stay ~30 s and
  detection runs near 1 Hz with no new `detection_*` clips.
- **Streams**: `cctv` is active again (record on, detection on, model
  `v380-cctv:416`, threshold 50%, exclude `potted plant, fence`, 30 s
  segments, `max_storage_mb = 127427`); `arsip` (640x360 transcode) is disabled
  (`enabled=0`, `streaming_enabled=0`, `record=0`,
  `detection_based_recording=0`) and removed from go2rtc. Switch backup:
  `/root/switch-cctv-20261231192946`. After LightNVR starts, the guard refresh
  closes any startup detection clip and keeps detection annotation-only on
  `cctv`; continuous segments rotate every 30 s.
- **Repo**: `/home/axioo/objdet` fast-forwarded from `1673b75` to `f5611b4`;
  pre-existing local edits and untracked bench/backup files are preserved in
  `/home/axioo/objdet-local-backup-20261231190913`.

## Patched LightNVR binary (local build, superseded 2026-12-31)

The stock 0.51.1 release caps `/api/detection/results` at 20 rows per query,
which breaks the playback overlay at 1 Hz detection (see finding 22). The
running binary was therefore a local build of tag v0.51.1 until the official
0.51.3 package replaced it on 2026-12-31; the backup is under
`/root/axioo-upgrade-20261231190447`.

- source: `/root/lightnvr-build` (Release, `ENABLE_SOD=OFF`, `ENABLE_LITERT=OFF`, `BUILD_TESTS=OFF`, go2rtc ON, libuv+llhttp)
- patch: `docs/patches/lightnvr-0.51.1-unbounded-detections.patch`
  (`MAX_DETECTIONS` 20 -> 200 for live queries; playback queries allocate rows
  dynamically with no cap)
- installed at `/usr/bin/lightnvr`; the official 0.51.1 binary is kept at
  `/root/lightnvr-0.51.1-official.bak`

Verified after install: a 31 s segment returns 81/81 detections covering +0 to
+31 s; a 300 s window returns 592/592 (120 KB JSON).

## Native ONVIF/RTSP dual-lens camera (Toshiba t210-antix)

The Toshiba node (`toshiba@192.168.1.100`, antiX, LightNVR 0.50.1, Intel
Pentium U5600) uses a different camera from axioo: a single ONVIF device at
`192.168.1.103` with two lenses (one fixed, one PTZ) combined into one stacked
video frame. The old V380 camera and V380Decoder are removed; the camera speaks
RTSP and ONVIF directly.

Measured device facts:

| Item | Value |
| --- | --- |
| ONVIF | TCP `8899`; `/onvif/device_service`, `/onvif/media_service`, `/onvif/media2_service`, `/onvif/ptz_service`, `/onvif/image_service`, `/onvif/event_service` |
| RTSP | TCP `554`; main `rtsp://192.168.1.103:554/live/ch00_0`, sub `rtsp://192.168.1.103:554/live/ch00_1` |
| ONVIF identity | manufacturer `macro-video-soft`, model `IPCamera`, firmware `2.4`, ONVIF 17.12 |
| Profiles | `PROFILE_000` 2304x2592 H264; `PROFILE_001` 640x720 H264 |
| Layout | one video source; the frame is two 16:9 views stacked vertically (two 2304x1296 for main, two 640x360 for sub) |
| Audio | AAC 8 kHz mono in both streams (no transcoding needed) |
| Auth | ONVIF and RTSP answered without credentials on the camera LAN |

Native pipeline:

```sh
sudo sh configure-onvif-camera.sh \
  --user toshiba \
  --main-rtsp rtsp://192.168.1.103:554/live/ch00_0 \
  --sub-rtsp  rtsp://192.168.1.103:554/live/ch00_1 \
  --onvif-port 8899 --onvif-profile PROFILE_000 \
  --width 2304 --height 2592 --fps 15 \
  --detect-model yolo11:640 \
  --remove-v380decoder
```

The script backs up the DB, go2rtc config and detectd run file under
`/root/onvif-camera-*`, stops and removes `v380decoder`, updates the `cctv`
stream row, writes `/etc/sv/detectd/run` when `--detect-model` is given, and
restarts LightNVR. LightNVR generates two go2rtc streams from the row:

```
cctv:     rtsp://192.168.1.103:554/live/ch00_0#transport=tcp#timeout=30
cctv_sub: rtsp://192.168.1.103:554/live/ch00_1#transport=tcp#timeout=30
```

Stream row key values: `url` = main, `sub_stream_url` = sub, `detection_url` =
`rtsp://127.0.0.1:8554/cctv_sub`, `width=2304`, `height=2592`, `fps=15`,
`record=1`, `record_audio=1`, `segment_duration=30`,
`detection_based_recording=1`, `detection_model=api-detection`,
`detection_threshold=0.25`, `detection_interval=1`, `is_onvif=1`,
`onvif_port=8899`, `onvif_profile=PROFILE_000`, `ptz_enabled=1`,
`backchannel_enabled=0`, and `max_storage_mb` = 85% of `/var/lib/lightnvr`.
Detection uses `cctv_sub` so it samples both views at 1 Hz without decoding the
6 MP main stream.

Measured after applying:

- Main recording: 30 s MP4 segments contain H264 **2304x2592 @ 15 fps** plus
  AAC **8000 Hz mono**, ~770 KB per 30 s segment on the test view; continuous
  recording is active and `annotation_only=true` so detection annotates the
  continuous recording rather than writing separate clips.
- Detection: sub stream connected at 640x720; generic **YOLO11n COCO at 640**
  (`DETECTD_MODEL=yolo11:640`) detects the car in both stacked camera views
  (0.92 and 0.90) with no false bus/truck. Worker calls take 680-750 ms
  (occasional ~1.0-1.1 s), LightNVR samples at ~1 s cadence, load ~0.7.
  `v380-cctv:416` was tested instead and rejected here: it produced one car box
  plus false `bus` 0.53 / `truck` 0.26 on the same frame and cannot resolve the
  two stacked views. Latest repo `detectd.py`, rebuilt `nanodet_worker`, and all
  models from `fetch-models.sh` are installed.
- ONVIF/PTZ: device confirms `GetServices`, `GetProfiles`, `GetConfigurations`,
  `GetStatus`, `GetNodes`; profiles `PROFILE_000`/`PROFILE_001` report PTZ and
  PTZ node `PTZNODE_000` supports continuous pan/tilt/zoom. Stream row has
  `ptz_enabled=1`, `is_onvif=1`, `onvif_port=8899`, `onvif_profile=PROFILE_000`.
- UI: `http://192.168.1.100:3000` returns 200. Live view works through
  LightNVR's own HLS writer (`force_native_hls = true`, `webrtc_disabled =
  true` in `/etc/lightnvr/lightnvr.ini`, applied by `fix-liveview-native-hls.sh`);
  go2rtc WebRTC gave a muted track with no frames and go2rtc HLS returned 404
  for init/segments (finding 29). Headless Chrome measured 2304x2592 video,
  `readyState=4`, advancing `currentTime`, with the detection overlay drawn.
- LightNVR upgraded from 0.50.1 to 0.51.3, which includes the playback
  detection-limit fix (#1879 / PR #1880); `[detection] playback_limit = 0`
  (unlimited rows for bounded start/end playback queries; live queries keep
  the 20-row cap). Backup: `/root/lightnvr-upgrade-20261230163842`.
- `install-detection-guards.sh` installed `/etc/sv/detect-annotate` (refreshes
  every enabled stream with `record=1` and `detection_based_recording=1` 30 s
  after each LightNVR start so detection stays annotation-only and writes no
  `detection_*` clips; currently `cctv` and `v360`) and `/etc/sv/record-watchdog`
  (checks each recording stream). Verified a refresh stopped a duplicate
  detection clip and the next detections annotated the continuous recording
  without writing a new clip.
- Sub stream removed for `cctv` (2026-12-31): timeline playback showed
  detection boxes out of sync with the main recording (a 10:55:13 person event
  had no matching person box at that time; `Detection boxes` appeared later).
  Even though the camera's sub and main streams were within ~1 s when
  snapshotted live, detection was sampled from `cctv_sub` while recording used
  the main stream. `sub_stream_url=''` and `detection_url=''` on `cctv` so
  go2rtc no longer pulls `/live/ch00_1` and detection runs on the main stream
  keyframes (measured cadence ~3 s at the camera's 2 s GOP). Backup:
  `/root/remove-cctv-sub-20261231111943/lightnvr.db`.
- `v380decoder` service and directory removed; ports 8999/8080 no longer
  listened on.
- Detection model caveat: the repo's 11-class `v380-cctv` model was trained on
  axioo's old outdoor fixed view; on this dual-lens camera the generic 80-class
  YOLO11n was better. Retrain a camera-specific model on frames from this
  device when its final scene is set.

Host time on this laptop is reset by a dead RTC (`Jan 1 2009` at boot); `chrony`
is installed as a runit service `/etc/sv/chronyd` with the default Debian NTP
pool and internet via DHCP on `eth0`, and `hwclock --systohc` is run after sync.

## V360 Pro / FH8616 camera through PPCS -> RTSP decoder (Toshiba t210-antix)

A second camera, a V360 Pro / FH8616 unit, is attached through
`rughinnit/v360-FH8616-ppcs2rtsp-decoder` release `v0.2.0` because the camera
exposes no RTSP/ONVIF service on its own: it only speaks proprietary PPCS over
UDP 32108. The Linux x86_64 release binary (`sha256
d501147749ff1f96d3a817c41703d618630f1f7d37c2dbf6c960996b539fe561`) is installed
at `/opt/v360-rtsp/v360_rtsp_native` and runs as a runit service
`/etc/sv/v360-rtsp` under the `toshiba` user. `configure-v360-ppcs-camera.sh`
reproduces the decoder install, config, LightNVR stream row and service.
`v0.2.0` adds an ONVIF server (Device, Media, PTZ, Imaging, WS-Discovery), plus
the LED/IR/white-light HTTP endpoints; the ONVIF profile is `profile_main`.
`GET /api/light` was verified after the upgrade (mode 3 `ai_smart_light`). The
previous `v0.1.2` binary is kept at
`/root/v360-v020-20261230230153/v360_rtsp_native.v0.1.2` (and
`/root/v360-rtsp-v0.1.2-20261230230153`) for rollback.

- Camera IP: DHCP; on 2026-12-31 the leases swapped again, so the V360 camera
  (MAC `8c:bd:37:8a:9b:89`) is at `192.168.1.103` and the dual-lens Toshiba
  camera (MAC `38:2a:8c:3f:ab:cb`) is at `192.168.1.102`. Decoder config
  (`camera_ip=192.168.1.103`) and LightNVR `cctv` URLs (`.102`) were updated.
  The router has no DHCP reservation/static-IP binding and the cameras cannot
  be configured with static IPs, so `/etc/sv/camera-ip-guard` (installed by
  `install-camera-ip-guard.sh`) tracks the two camera MACs in the kernel
  neighbour table and, after two consistent observations (~30 s), rewrites the
  V360 `camera_ip` (restarting `v360-rtsp`) and the LightNVR `cctv` URL host
  (restarting LightNVR). Tested by forcing the V360 config to the wrong IP:
  the guard detected `camera_ip .102 -> .103` and restored streaming.
  Earlier the same unit appeared as `.104` and `.102`.
- Camera PPCS: UDP `32108`; DID and device password are in
  `/etc/v360-rtsp/v360_rtsp.json` (mode 600, toshiba, not in git).
- Decoder listeners: RTSP `127.0.0.1:8556/v360` (loopback only; go2rtc owns
  `127.0.0.1:8554`), HTTP API `0.0.0.0:8080/api/status`, ONVIF HTTP
  `0.0.0.0:8000/onvif/device_service`, WS-Discovery UDP `3702`; the nftables
  `lightnvr_portguard` table blocks TCP 8000/8080/8999 and UDP 3702 on
  non-loopback interfaces, so only local LightNVR reaches them. Decoder CPU was
  about 3-4% of one core.
- Decoder output: H264 Main 1280x720 @ 15 fps, G.711A (PCMA) 8 kHz mono audio.
- LightNVR stream `v360`: `url = rtsp://127.0.0.1:8556/v360`,
  `go2rtc_source_override = ffmpeg:rtsp://127.0.0.1:8556/v360#video=copy#audio=aac`,
  `detection_url = rtsp://127.0.0.1:8554/v360` (go2rtc), `width=1280`,
  `height=720`, `fps=15`, `record=1`, `record_audio=1`, `segment_duration=30`,
  `detection_based_recording=1`, `detection_threshold=0.25`,
  `detection_interval=5` (kept slower than `cctv`'s 1 s so two cameras do not
  saturate the two U9 cores), `is_onvif=1`, `onvif_port=8000`,
  `onvif_profile=profile_main`, `ptz_enabled=1`, `ptz_has_home=1`,
  `max_storage_mb=50000`. The existing `cctv` cap is also 50000 so both streams
  together stay under 85% of the 117 GB disk.
- The go2rtc `ffmpeg` source copies video and transcodes G.711A to AAC; this
  avoids the FAAC/`AVERROR_EOF` recording corruption from finding 16. One extra
  ffmpeg process uses about 5% of one core.
- Verified: 30 s MP4 segments contain H264 Main 1280x720 plus AAC LC 8000 Hz
  mono; `v360` and `cctv` both show `Running` in `/api/streams`; LightNVR live
  view plays both in one headless Chrome session at 2304x2592 and 1280x720 with
  `readyState=4` and advancing `currentTime`; the v360 detector worker is called
  every 5 s (~0.7-0.8 s inference) and returns no COCO objects for the current
  dark IR view. `detect-annotate` refreshes both streams 30 s after a LightNVR
  start; refresh of the override stream restarts go2rtc briefly, so recording
  resumes after a few seconds. Load with both cameras is around 2.0-2.6 on the
  two-core U5600.
- Detection tuning applied after inspecting results: `detection_threshold=0.5`
  and `detection_object_filter='include'` with
  `person,car,motorcycle,bicycle,truck,dog,cat` on both streams. In 12 h before
  tuning, `cctv` stored 17,916 `bus` (avg 0.41), 4,105 `train` (avg 0.33) and
  3,925 `person` rows (avg 0.35, mostly tiny 0.03x0.06 false boxes at the top
  edge), and `v360` stored 3 full-frame `bench` false boxes. After the change,
  detectd still returns raw `bus` on the building, but LightNVR's include filter
  drops it and stores only the real `car` (0.68-0.78) on `cctv`; no `bus`,
  `train`, or `bench` rows are stored.
- Live-view control verified after the v0.2.0 upgrade: LightNVR discovers
  `http://127.0.0.1:8000/onvif/ptz_service`; `GET
  /api/streams/v360/ptz/capabilities` returns `ptz_enabled=true`,
  `has_pan_tilt=true`, continuous/absolute/relative/home supported, and
  `POST /api/streams/v360/ptz/move` (`pan=0.15`) plus `POST .../ptz/stop`
  return 200 through LightNVR; ONVIF `GetProfiles`, `GetStreamUri`, `GetStatus`,
  `GetNodes`, `GetServices`, and `GetImagingSettings` answer 200. The v360
  tile now has the PTZ toggle in the live view UI; the camera pan/tilt motor
  response itself was not visually confirmed.

The camera's own SD-card `.appcfg` RTSP/ONVIF unlock (QianNiao FH8616 research)
is an alternative, but this deployment uses the PPCS decoder so it does not
depend on the camera's SD-card configuration.
