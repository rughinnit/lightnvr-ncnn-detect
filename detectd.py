#!/usr/bin/env python3
"""LightNVR-compatible object detection API backed by ncnn.

Implements the light-object-detect contract that LightNVR's `api` detection
engine speaks:

    POST /api/v1/detect?confidence_threshold=<0-1>
    Content-Type: multipart/form-data, one `file` part with a JPEG

    -> {"detections": [{"label": "person", "confidence": 0.91,
                        "x_min": 0.1, "y_min": 0.2,
                        "x_max": 0.4, "y_max": 0.8}]}

Inference runs in a persistent C++ worker (nanodet_worker) so the network is
loaded once; the worker is restarted automatically if it dies.

Environment:
    DETECTD_HOST    default 127.0.0.1
    DETECTD_PORT    default 9001
    DETECTD_MODEL   nanodet (320) or yolo11 (640), default yolo11
    DETECTD_PARAM   default models/<model>.param
    DETECTD_BIN     default models/<model>.bin
    DETECTD_THREADS default 2
"""

from __future__ import annotations

import base64
import json
import os
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HOST = os.environ.get("DETECTD_HOST", "127.0.0.1")
PORT = int(os.environ.get("DETECTD_PORT", "9001"))
MODEL = os.environ.get("DETECTD_MODEL", "yolo11")
THREADS = os.environ.get("DETECTD_THREADS", "2")

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
WORKER = os.environ.get("DETECTD_WORKER", os.path.join(BASE_DIR, "nanodet_worker"))

_DEFAULT_MODELS = {
    "yolo11": ("models/yolo11n.ncnn.param", "models/yolo11n.ncnn.bin"),
    "nanodet": ("models/nanodet_m.param", "models/nanodet_m.bin"),
}
if MODEL not in _DEFAULT_MODELS:
    raise SystemExit(f"unknown DETECTD_MODEL={MODEL!r}, expected one of {sorted(_DEFAULT_MODELS)}")

_default_param, _default_bin = _DEFAULT_MODELS[MODEL]
MODEL_PARAM = os.environ.get("DETECTD_PARAM", os.path.join(BASE_DIR, _default_param))
MODEL_BIN = os.environ.get("DETECTD_BIN", os.path.join(BASE_DIR, _default_bin))

MAX_BODY = 24 * 1024 * 1024
CAPTURE_DIR = os.environ.get("DETECTD_CAPTURE_DIR", os.path.join(BASE_DIR, "night-frames"))
CAPTURE_MAX = 100
CAPTURE_EVERY = 15.0

_capture_count = 0
_capture_last = 0.0

_lock = threading.Lock()
_proc: subprocess.Popen | None = None


def worker_start() -> subprocess.Popen:
    proc = subprocess.Popen(
        [WORKER, MODEL_PARAM, MODEL_BIN, THREADS, MODEL],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=None,
        bufsize=0,
        text=False,
    )
    print(f"detectd: worker started pid={proc.pid} model={MODEL}", file=sys.stderr, flush=True)
    return proc


def worker_infer(jpeg: bytes, threshold: float) -> dict:
    """Send one JPEG to the worker and return its parsed JSON reply."""
    global _proc
    payload = f"{threshold:.3f} ".encode() + base64.b64encode(jpeg) + b"\n"

    with _lock:
        for attempt in (0, 1):
            if _proc is None or _proc.poll() is not None:
                _proc = worker_start()
            try:
                _proc.stdin.write(payload)
                _proc.stdin.flush()
                line = _proc.stdout.readline()
                if not line:
                    raise BrokenPipeError("worker closed stdout")
                return json.loads(line.decode("utf-8", "replace"))
            except Exception as exc:  # noqa: BLE001 - restart once, then report
                print(f"detectd: worker error ({exc}), restarting", file=sys.stderr, flush=True)
                try:
                    _proc.kill()
                except Exception:  # noqa: BLE001
                    pass
                _proc = None
                if attempt:
                    raise
    return {}


def parse_multipart(body: bytes, content_type: str) -> bytes | None:
    marker = "boundary="
    idx = content_type.find(marker)
    if idx < 0:
        return None
    boundary = content_type[idx + len(marker):].split(";")[0].strip().strip('"')
    if not boundary:
        return None
    sep = b"--" + boundary.encode()
    for part in body.split(sep):
        head, sep_bytes, data = part.partition(b"\r\n\r\n")
        if not sep_bytes:
            continue
        if b'name="file"' in head or b'name="image"' in head:
            if data.endswith(b"\r\n"):
                data = data[:-2]
            return data
    return None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:  # keep stderr readable
        pass

    def _send(self, code: int, payload: dict) -> None:
        data = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:  # noqa: N802
        path = urlparse(self.path).path
        if path in ("/health", "/healthz"):
            self._send(200, {"status": "ok", "backend": "ncnn", "model": MODEL})
        elif path == "/":
            self._send(200, {"service": "ncnn-detect", "model": MODEL, "api": "/api/v1/detect"})
        elif path == "/api/v1/backends":
            self._send(200, {"backends": ["ncnn"], "default": "ncnn", "model": MODEL})
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        if parsed.path != "/api/v1/detect":
            self._send(404, {"error": "not found"})
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._send(400, {"error": "bad content-length"})
            return
        if length <= 0 or length > MAX_BODY:
            self._send(400, {"error": "bad body size"})
            return

        body = self.rfile.read(length)
        ctype = self.headers.get("Content-Type", "")

        if ctype.startswith("multipart/form-data"):
            jpeg = parse_multipart(body, ctype)
        elif ctype.startswith("application/json"):
            try:
                doc = json.loads(body)
                jpeg = base64.b64decode(doc.get("data") or doc.get("image") or "")
            except Exception:  # noqa: BLE001
                jpeg = None
        else:
            jpeg = body if body[:2] == b"\xff\xd8" else None

        if not jpeg:
            self._send(400, {"error": "no image found; send multipart file part or base64 data"})
            return

        if jpeg[:2] != b"\xff\xd8" and not jpeg[:8].startswith(b"\x89PNG"):
            self._send(400, {"error": "payload is not a JPEG/PNG"})
            return

        qs = parse_qs(parsed.query)
        try:
            threshold = float(qs.get("confidence_threshold", ["0.4"])[0])
        except ValueError:
            threshold = 0.4
        threshold = max(0.01, min(0.99, threshold))

        classes = qs.get("filter_classes", [""])[0]
        allowed = {c.strip() for c in classes.split(",") if c.strip()}

        started = time.monotonic()
        try:
            reply = worker_infer(jpeg, threshold)
        except Exception as exc:  # noqa: BLE001
            self._send(503, {"error": f"inference failed: {exc}"})
            return

        if "error" in reply:
            self._send(422, reply)
            return

        raw = reply.get("detections", [])
        dets = [d for d in raw if d.get("label") in allowed] if allowed else raw

        labels = ", ".join(f"{d.get('label')}:{d.get('confidence', 0):.2f}" for d in raw[:6])
        if len(raw) > 6:
            labels += f", +{len(raw) - 6} more"

        night = bool(reply.get("night"))
        motion = float(reply.get("motion", 0.0))
        used_thr = float(reply.get("threshold", threshold))

        global _capture_count, _capture_last
        if night and _capture_count < CAPTURE_MAX and (time.time() - _capture_last) > CAPTURE_EVERY:
            try:
                os.makedirs(CAPTURE_DIR, exist_ok=True)
                name = time.strftime("night_%Y%m%d_%H%M%S.jpg")
                with open(os.path.join(CAPTURE_DIR, name), "wb") as fh:
                    fh.write(jpeg)
                _capture_count += 1
                _capture_last = time.time()
            except Exception as exc:  # noqa: BLE001
                print(f"detectd: capture failed: {exc}", file=sys.stderr, flush=True)

        elapsed = (time.monotonic() - started) * 1000.0
        print(
            f"detectd: {len(jpeg)} B night={night} motion={motion:.4f} thr={used_thr:.2f} "
            f"-> raw {len(raw)} [{labels}] kept {len(dets)} in {elapsed:.0f} ms",
            file=sys.stderr,
            flush=True,
        )
        self._send(200, {"detections": dets, "backend": "ncnn", "model": MODEL,
                         "elapsed_ms": round(elapsed, 1)})


def main() -> int:
    if not os.path.exists(WORKER):
        print(f"detectd: worker not found: {WORKER}", file=sys.stderr)
        return 1

    global _proc
    _proc = worker_start()
    time.sleep(0.3)
    if _proc.poll() is not None:
        print("detectd: worker exited during startup", file=sys.stderr)
        return 1

    server = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"detectd: listening on http://{HOST}:{PORT}/api/v1/detect model={MODEL}",
          file=sys.stderr, flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        if _proc is not None:
            _proc.kill()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

