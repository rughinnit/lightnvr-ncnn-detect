#!/bin/sh
# Download the detector models and the test image, verifying every checksum.
set -eu

cd "$(dirname "$0")"
mkdir -p models images

ASSETS=https://raw.githubusercontent.com/nihui/ncnn-assets/master/models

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

echo "all assets verified"

