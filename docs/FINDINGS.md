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

