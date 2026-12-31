# Manifest

Everything below was measured on the target machine, not estimated.

## Host

| Item | Value |
| --- | --- |
| CPU | Intel Core 2 Duo T6400, 2.00 GHz, 2 threads, Penryn |
| SIMD | SSE, SSE2, SSSE3, SSE4.1. No AVX, AVX2, FMA, F16C |
| RAM | 1845 MB, no swap on the host volume |
| OS | Debian GNU/Linux 13 (trixie), kernel 6.12.107+deb13-amd64 |
| Toolchain | gcc 14.2.0, cmake 3.31.6, python 3.13.5 |

## Dependencies

| Component | Pinned version |
| --- | --- |
| ncnn | commit `e8a008917ed6e477b14abf48ccb3a95fe6a778f6` (2026-11-26) |
| nanodet_m.param | sha256 `8543dccd5604ded10d06bdb2b2f702f8f2f1dac09652c81750f21bf0a6e3f1a8` |
| nanodet_m.bin | sha256 `8d7f846cfc340a3ef66389f174a66819709f7182b9d35788ee1506679caac65e` |
| yolo11n.ncnn.param | sha256 `3e928cc8b0718835af46d04c01266705c8a430159d0e48739549a873e7294ec1` |
| yolo11n.ncnn.bin | sha256 `2e1b06fa4210739a71d0bf3132e2f6560e46281e8e071292f2857b3bda726285` |
| nanodet-plus-m_416.param | sha256 `d79e18ecd8595081bb29fdf0c790a47fcea96fbf58598350569a92e71e915b72` |
| nanodet-plus-m_416.bin | sha256 `f7555ca6cb9650ee41e2f0a53fdf46b6e187a2a09792208d8c3eec033b6ac615` |
| nanodet-plus-m_416_ncnn.zip | sha256 `16696bb22b77f04d2e098ec1c2ac079d10e7ea94e2c1e0228934345a1bc429e1` |
| v380-cctv.ncnn.param | sha256 `cc7f76750554c3cc8cad2aa2d2ecaa9dd5ad48b76b1aeffb2713c20633528926` (HF `rughinnit/v380-cctv`) |
| v380-cctv.ncnn.bin | sha256 `fe64f111c750891308f020ed5fab4c1a31ab68ed93d57c5278ebbee10251b866` (HF `rughinnit/v380-cctv`) |
| bus.jpg | sha256 `c02019c4979c191eb739ddd944445ef408dad5679acab6fd520ef9d434bfbc63` |
| LightNVR | 0.51.3 trixie amd64 `.deb` (local 0.51.1 build superseded) |
| V380Decoder | PyanSofyan/V380Decoder v1.0.4 `linux-x64` (sha256 `2da1ec26666ff91a382986a800bc6ff3b5268bf9233cd946a286151dd7d54232`) |

## Build notes

- `build.sh` pins the ncnn commit and passes `AVX/AVX2/AVX512/FMA/F16C=OFF`.
  Without those flags the resulting binary contains AVX instructions and dies
  with SIGILL on this CPU.
- `NCNN_SIMPLEOCV=ON` is required: the worker decodes JPEG with `cv::imdecode`,
  which lives in ncnn's bundled simpleocv.
- ncnn compiles x86 code with `-msse2 -msse` only. Its `__SSE4_1__` paths are
  gated behind the AVX options, so a Penryn gets SSE2 kernels.
- A second build with `-mssse3 -msse4.1` was measured and gave no gain
  (145.6 ms vs 147.0 ms on NanoDet-m 320, identical on YOLO11n 320), so the
  SSE2 build is the one shipped here.

## Measurements

Forward pass only, `bench_det`, 2 threads, decoding outputs included:

| Model | Input | Average |
| --- | --- | --- |
| FastestDet | 352x352 | 60 ms, 16.8 FPS |
| NanoDet-m | 320x320 | 145 ms, 6.9 FPS |
| NanoDet-m | 416x416 | 276 ms, 3.6 FPS |
| YOLO11n | 320x320 | 215 ms, 4.6 FPS |
| YOLO11n | 640x640 | 1010 ms, 1.0 FPS |
| MobileNet-SSD | 300x300 | 305 ms, 3.3 FPS |
| MobileNet-SSD int8 | 300x300 | 208 ms, 4.8 FPS |

One thread: NanoDet-m 320 goes from 145 ms to 181 ms, YOLO11n 320 from 215 ms
to 290 ms. Two threads gain only about 25%, which is memory bandwidth on the
bound.

End to end through `detectd.py` (multipart parse, JPEG decode, letterbox,
inference, JSON): 167 to 181 ms per 810x1080 frame.

## Verified behaviour

- `POST /api/v1/detect?backend=onnx&confidence_threshold=0.5&return_image=false`
  with a multipart `file` part, exactly as LightNVR sends it, returns detections
  in the light-object-detect schema with normalized 0-1 boxes.
- `bus.jpg` yields bus 0.5655 and three people at 0.7864, 0.6742, 0.5312,
  matching `ncnn/examples/nanodet` output for the same image.
- The worker survives repeated requests without reloading the model (10
  consecutive requests, one process).

