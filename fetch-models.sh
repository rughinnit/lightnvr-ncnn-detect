#!/bin/sh
# Download the detector models and the test image, verifying every checksum.
set -eu

cd "$(dirname "$0")"
mkdir -p models images

ASSETS=https://raw.githubusercontent.com/nihui/ncnn-assets/master/models
PLUS_ZIP=https://github.com/RangiLyu/nanodet/releases/download/v1.0.0-alpha-1/nanodet-plus-m_416_ncnn.zip
PLUS_ZIP_SHA=16696bb22b77f04d2e098ec1c2ac079d10e7ea94e2c1e0228934345a1bc429e1
PLUS_PARAM_SHA=d79e18ecd8595081bb29fdf0c790a47fcea96fbf58598350569a92e71e915b72
PLUS_BIN_SHA=f7555ca6cb9650ee41e2f0a53fdf46b6e187a2a09792208d8c3eec033b6ac615

fetch() {
    url=$1
    out=$2
    sha=$3
    if [ -s "$out" ] && printf '%s  %s\n' "$sha" "$out" | sha256sum -c --status; then
        echo "ok      $out"
        return 0
    fi
    echo "fetch   $out"
    curl -fsSL -o "$out" "$url"
    printf '%s  %s\n' "$sha" "$out" | sha256sum -c
}

fetch "$ASSETS/nanodet_m.param"     models/nanodet_m.param     8543dccd5604ded10d06bdb2b2f702f8f2f1dac09652c81750f21bf0a6e3f1a8
fetch "$ASSETS/nanodet_m.bin"       models/nanodet_m.bin       8d7f846cfc340a3ef66389f174a66819709f7182b9d35788ee1506679caac65e
fetch "$ASSETS/yolo11n.ncnn.param"  models/yolo11n.ncnn.param  3e928cc8b0718835af46d04c01266705c8a430159d0e48739549a873e7294ec1
fetch "$ASSETS/yolo11n.ncnn.bin"    models/yolo11n.ncnn.bin    2e1b06fa4210739a71d0bf3132e2f6560e46281e8e071292f2857b3bda726285
fetch "https://ultralytics.com/images/bus.jpg" images/bus.jpg  c02019c4979c191eb739ddd944445ef408dad5679acab6fd520ef9d434bfbc63

# Fine-tuned 4-class camera model (YOLO11n, 416x256), stored as weights only on
# the Hugging Face Hub; no training images are published.
fetch "https://huggingface.co/rughinnit/axioo-nvr-yolo11n-camera/resolve/main/nvr-yolo11n.ncnn.param" \
      models/nvr-yolo11n.ncnn.param e77c84765f2d65efdae2725af40f1393c25ea18fe98f965f41d623880efc5fbe
fetch "https://huggingface.co/rughinnit/axioo-nvr-yolo11n-camera/resolve/main/nvr-yolo11n.ncnn.bin" \
      models/nvr-yolo11n.ncnn.bin a171e4f54956378743dd648f1ab13f90d8eed50432011afa31cc2f35161d080e

# NanoDet-Plus-m-416 is distributed only as a zip on the upstream release page.
fetch_plus() {
    if [ -s models/nanodet-plus-m_416.param ] && [ -s models/nanodet-plus-m_416.bin ] && \
       printf '%s  %s\n%s  %s\n' \
           "$PLUS_PARAM_SHA" models/nanodet-plus-m_416.param \
           "$PLUS_BIN_SHA" models/nanodet-plus-m_416.bin | sha256sum -c --status; then
        echo "ok      models/nanodet-plus-m_416.param"
        echo "ok      models/nanodet-plus-m_416.bin"
        return 0
    fi
    echo "fetch   nanodet-plus-m_416_ncnn.zip"
    tmp=$(mktemp -d)
    curl -fsSL -o "$tmp/plus.zip" "$PLUS_ZIP"
    printf '%s  %s\n' "$PLUS_ZIP_SHA" "$tmp/plus.zip" | sha256sum -c
    python3 -m zipfile -e "$tmp/plus.zip" "$tmp"
    cp "$tmp/nanodet-plus-m_416.param" models/nanodet-plus-m_416.param
    cp "$tmp/nanodet-plus-m_416.bin" models/nanodet-plus-m_416.bin
    rm -rf "$tmp"
    printf '%s  %s\n%s  %s\n' \
        "$PLUS_PARAM_SHA" models/nanodet-plus-m_416.param \
        "$PLUS_BIN_SHA" models/nanodet-plus-m_416.bin | sha256sum -c
}

fetch_plus

echo "all assets verified"
