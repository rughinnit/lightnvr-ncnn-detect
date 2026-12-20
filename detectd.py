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
loaded once; each worker is restarted automatically if it dies. Several
models can run per request and their detections are merged, which lets a
lightweight NanoDet model and the higher-accuracy NanoDet-Plus model cover each
other:

    DETECTD_MODEL=nanodet:416,nanodet_plus:416

Environment:
    DETECTD_HOST    default 127.0.0.1
    DETECTD_PORT    default 9001
    DETECTD_MODEL   comma-separated <kind>[:size][@min_conf] list, kinds:
                    v380-cctv, nanodet, nanodet_raw, nanodet_plus, yolo11,
                    yolo11_cam (alias of v380-cctv); default yolo11
    DETECTD_PARAM   override param path when a single model is configured
    DETECTD_BIN     override bin path when a single model is configured
    DETECTD_SIZE    override target size for every configured model
    DETECTD_THREADS OpenMP threads per worker (default 1 with several models,
                    2 with one)
"""

from __future__ import annotations

import base64
import concurrent.futures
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
_MODEL_ENV = os.environ.get("DETECTD_MODEL", "yolo11")

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
WORKER = os.environ.get("DETECTD_WORKER", os.path.join(BASE_DIR, "nanodet_worker"))

# kind -> (default param, default bin, default target size)
_DEFAULT_MODELS = {
    "yolo11": ("models/yolo11n.ncnn.param", "models/yolo11n.ncnn.bin", 640),
    "v380-cctv": ("models/v380-cctv.ncnn.param", "models/v380-cctv.ncnn.bin", 416),
    "yolo11_cam": ("models/v380-cctv.ncnn.param", "models/v380-cctv.ncnn.bin", 416),
    "nanodet": ("models/nanodet_m.param", "models/nanodet_m.bin", 320),
    "nanodet_raw": ("models/nanodet_m.param", "models/nanodet_m.bin", 360),
    "nanodet_plus": ("models/nanodet-plus-m_416.param", "models/nanodet-plus-m_416.bin", 416),
}
MODEL = _MODEL_ENV
_SIZE_OVERRIDE = os.environ.get("DETECTD_SIZE", "").strip()

MODEL_SPECS: list[dict] = []
for _token in [t.strip() for t in MODEL.split(",") if t.strip()]:
    _kind, _, _rest = _token.partition(":")
    _kind = _kind.strip()
    if _kind not in _DEFAULT_MODELS:
        raise SystemExit(f"unknown DETECTD_MODEL={_kind!r}, expected one of {sorted(_DEFAULT_MODELS)}")
    _size_part, _, _floor_part = _rest.partition("@")
    _param, _bin, _size = _DEFAULT_MODELS[_kind]
    if _size_part:
        try:
            _size = int(_size_part)
        except ValueError:
            raise SystemExit(f"bad model size in DETECTD_MODEL={_token!r}")
    _min_conf = 0.0
    if _floor_part:
        try:
            _min_conf = max(0.0, min(0.99, float(_floor_part)))
        except ValueError:
            raise SystemExit(f"bad model confidence floor in DETECTD_MODEL={_token!r}")
    if _SIZE_OVERRIDE:
        try:
            _size = int(_SIZE_OVERRIDE)
        except ValueError:
            raise SystemExit(f"bad DETECTD_SIZE={_SIZE_OVERRIDE!r}")
    MODEL_SPECS.append({
        "kind": _kind,
        "size": _size,
        "min_conf": _min_conf,
        "param": os.path.join(BASE_DIR, _param),
        "bin": os.path.join(BASE_DIR, _bin),
        "proc": None,
        "lock": threading.Lock(),
    })

if not MODEL_SPECS:
    raise SystemExit("DETECTD_MODEL must name at least one model")
if len(MODEL_SPECS) == 1:
    if os.environ.get("DETECTD_PARAM"):
        MODEL_SPECS[0]["param"] = os.environ["DETECTD_PARAM"]
    if os.environ.get("DETECTD_BIN"):
        MODEL_SPECS[0]["bin"] = os.environ["DETECTD_BIN"]

# One OpenMP thread per worker when several models run side by side on the
# two-core target; each worker gets its own core via the request thread pool.
_env_threads = os.environ.get("DETECTD_THREADS", "").strip()
if _env_threads:
    try:
        THREADS = max(1, int(_env_threads))
    except ValueError:
        raise SystemExit(f"bad DETECTD_THREADS={_env_threads!r}")
else:
    THREADS = 1 if len(MODEL_SPECS) > 1 else 2

MAX_BODY = 24 * 1024 * 1024
CAPTURE_DIR = os.environ.get("DETECTD_CAPTURE_DIR", "")  # empty disables night capture
CAPTURE_MAX = 100
CAPTURE_EVERY = 15.0

_capture_count = 0
_capture_last = 0.0


def worker_start(spec: dict) -> subprocess.Popen:
    proc = subprocess.Popen(
        [WORKER, spec["param"], spec["bin"], str(THREADS), spec["kind"], str(spec["size"])],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=None,
        bufsize=0,
        text=False,
    )
    print(f"detectd: worker started pid={proc.pid} model={spec['kind']}:{spec['size']}",
          file=sys.stderr, flush=True)
    return proc


def worker_call(spec: dict, payload: bytes) -> dict:
    """Send one encoded request to a worker, restarting it once on failure."""
    with spec["lock"]:
        for attempt in (0, 1):
            proc = spec.get("proc")
            if proc is None or proc.poll() is not None:
                proc = worker_start(spec)
                spec["proc"] = proc
            try:
                proc.stdin.write(payload)
                proc.stdin.flush()
                line = proc.stdout.readline()
                if not line:
                    raise BrokenPipeError("worker closed stdout")
                return json.loads(line.decode("utf-8", "replace"))
            except Exception as exc:  # noqa: BLE001 - restart once, then report
                print(f"detectd: worker error ({spec['kind']}: {exc}), restarting",
                      file=sys.stderr, flush=True)
                try:
                    proc.kill()
                except Exception:  # noqa: BLE001
                    pass
                spec["proc"] = None
                if attempt:
                    raise
    raise RuntimeError("unreachable")


def _iou(a: dict, b: dict) -> float:
    x0 = max(a["x_min"], b["x_min"])
    y0 = max(a["y_min"], b["y_min"])
    x1 = min(a["x_max"], b["x_max"])
    y1 = min(a["y_max"], b["y_max"])
    if x1 <= x0 or y1 <= y0:
        return 0.0
    inter = (x1 - x0) * (y1 - y0)
    area_a = (a["x_max"] - a["x_min"]) * (a["y_max"] - a["y_min"])
    area_b = (b["x_max"] - b["x_min"]) * (b["y_max"] - b["y_min"])
    union = area_a + area_b - inter
    return inter / union if union > 0 else 0.0


def _covered(a: dict, b: dict) -> float:
    """Overlap relative to the smaller box: 1.0 when one is inside the other."""
    x0 = max(a["x_min"], b["x_min"])
    y0 = max(a["y_min"], b["y_min"])
    x1 = min(a["x_max"], b["x_max"])
    y1 = min(a["y_max"], b["y_max"])
    if x1 <= x0 or y1 <= y0:
        return 0.0
    inter = (x1 - x0) * (y1 - y0)
    smaller = min((a["x_max"] - a["x_min"]) * (a["y_max"] - a["y_min"]),
                  (b["x_max"] - b["x_min"]) * (b["y_max"] - b["y_min"]))
    return inter / smaller if smaller > 0 else 0.0


def merge_detections(batches: list[list[dict]], iou_thr: float = 0.5) -> list[dict]:
    """Merge per-model detections, dropping same-label boxes that duplicate or
    sit inside a higher-confidence box (keeps the stronger detection)."""
    flat = [d for batch in batches for d in batch]
    flat.sort(key=lambda d: float(d.get("confidence", 0.0)), reverse=True)
    kept: list[dict] = []
    for det in flat:
        if any(k.get("label") == det.get("label") and
               (_iou(k, det) > iou_thr or _covered(k, det) > 0.8) for k in kept):
            continue
        kept.append(det)
    return kept


def worker_infer(jpeg: bytes, threshold: float) -> dict:
    """Run every configured worker on one JPEG and merge the replies."""
    encoded = base64.b64encode(jpeg)
    batches: list[list[dict]] = []
    nights: list[bool] = []
    errors: list[str] = []
    per_model: dict[str, int] = {}

    def payload_for(spec: dict) -> bytes:
        call_thr = max(threshold, float(spec.get("min_conf", 0.0)))
        return f"{call_thr:.3f} ".encode() + encoded + b"\n"

    def call_spec(spec: dict) -> dict:
        return worker_call(spec, payload_for(spec))

    def collect(spec: dict, reply: dict) -> None:
        if "error" in reply:
            raise RuntimeError(reply["error"])
        dets = reply.get("detections", [])
        batches.append(dets)
        nights.append(bool(reply.get("night")))
        per_model[f"{spec['kind']}:{spec['size']}"] = len(dets)

    if len(MODEL_SPECS) == 1:
        collect(MODEL_SPECS[0], call_spec(MODEL_SPECS[0]))
    else:
        # One worker per core: the models run side by side instead of serially.
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(MODEL_SPECS)) as pool:
            futures = {pool.submit(call_spec, spec): spec for spec in MODEL_SPECS}
            for fut in concurrent.futures.as_completed(futures):
                spec = futures[fut]
                try:
                    collect(spec, fut.result())
                except Exception as exc:  # noqa: BLE001
                    errors.append(f"{spec['kind']}:{spec['size']}: {exc}")

    if errors:
        print("detectd: model error(s): " + "; ".join(errors), file=sys.stderr, flush=True)
    if not batches:
        raise RuntimeError("; ".join(errors) or "no workers answered")

    return {
        "detections": merge_detections(batches),
        "night": any(nights),
        "threshold": threshold,
        "per_model": per_model,
    }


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
        models = [f"{s['kind']}:{s['size']}" for s in MODEL_SPECS]
        if path in ("/health", "/healthz"):
            self._send(200, {"status": "ok", "backend": "ncnn", "model": MODEL, "models": models})
        elif path == "/":
            self._send(200, {"service": "ncnn-detect", "model": MODEL, "models": models,
                             "api": "/api/v1/detect"})
        elif path == "/api/v1/backends":
            self._send(200, {"backends": ["ncnn"], "default": "ncnn", "model": MODEL,
                             "models": models})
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

        raw = reply.get("detections", [])
        dets = [d for d in raw if d.get("label") in allowed] if allowed else raw

        labels = ", ".join(f"{d.get('label')}:{d.get('confidence', 0):.2f}" for d in raw[:6])
        if len(raw) > 6:
            labels += f", +{len(raw) - 6} more"

        night = bool(reply.get("night"))
        used_thr = float(reply.get("threshold", threshold))

        global _capture_count, _capture_last
        if CAPTURE_DIR and night and _capture_count < CAPTURE_MAX and (time.time() - _capture_last) > CAPTURE_EVERY:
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
        detail = f" parts={reply.get('per_model')}" if len(MODEL_SPECS) > 1 else ""
        print(
            f"detectd: {len(jpeg)} B night={night} thr={used_thr:.2f} "
            f"-> raw {len(raw)} [{labels}] kept {len(dets)} in {elapsed:.0f} ms{detail}",
            file=sys.stderr,
            flush=True,
        )
        self._send(200, {"detections": dets, "backend": "ncnn", "model": MODEL,
                         "elapsed_ms": round(elapsed, 1)})


def main() -> int:
    if not os.path.exists(WORKER):
        print(f"detectd: worker not found: {WORKER}", file=sys.stderr)
        return 1

    for spec in MODEL_SPECS:
        for key in ("param", "bin"):
            if not os.path.exists(spec[key]):
                print(f"detectd: model file not found: {spec[key]}", file=sys.stderr)
                return 1
        proc = worker_start(spec)
        spec["proc"] = proc
        time.sleep(0.3)
        if proc.poll() is not None:
            print(f"detectd: worker exited during startup ({spec['kind']}:{spec['size']})",
                  file=sys.stderr)
            return 1

    server = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"detectd: listening on http://{HOST}:{PORT}/api/v1/detect model={MODEL} "
          f"workers={len(MODEL_SPECS)}", file=sys.stderr, flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        for spec in MODEL_SPECS:
            proc = spec.get("proc")
            if proc is not None:
                try:
                    proc.kill()
                except Exception:  # noqa: BLE001
                    pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
