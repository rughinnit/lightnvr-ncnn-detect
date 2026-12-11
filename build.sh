#!/bin/sh
# Build ncnn restricted to SSE2 and compile the detector service.
#
# Verified on Debian 13 (trixie), gcc 14.2, cmake 3.31.6, Intel Core 2 Duo
# T6400. Any x86-64 machine works; the flags keep the binary free of AVX,
# FMA and F16C instructions so it cannot SIGILL on 2008-era Penryn CPUs.
set -eu

NCNN_REPO=${NCNN_REPO:-https://github.com/Tencent/ncnn.git}
NCNN_COMMIT=${NCNN_COMMIT:-e8a008917ed6e477b14abf48ccb3a95fe6a778f6}
JOBS=${JOBS:-2}

cd "$(dirname "$0")"

if [ ! -d ncnn/.git ]; then
    echo "cloning ncnn"
    git clone --no-checkout "$NCNN_REPO" ncnn
fi
git -C ncnn checkout --force "$NCNN_COMMIT"

echo "configuring ncnn (SSE2 only, no Vulkan)"
cmake -B ncnn/build -S ncnn \
    -DCMAKE_BUILD_TYPE=Release \
    -DNCNN_VULKAN=OFF \
    -DNCNN_AVX=OFF \
    -DNCNN_AVX2=OFF \
    -DNCNN_AVX512=OFF \
    -DNCNN_FMA=OFF \
    -DNCNN_F16C=OFF \
    -DNCNN_SSE2=ON \
    -DNCNN_OPENMP=ON \
    -DNCNN_BUILD_TESTS=OFF \
    -DNCNN_BUILD_TOOLS=OFF \
    -DNCNN_BUILD_BENCHMARK=ON \
    -DNCNN_BUILD_EXAMPLES=ON \
    -DNCNN_SIMPLEOCV=ON \
    -DNCNN_PYTHON=OFF

cmake --build ncnn/build -j"$JOBS"

CXXFLAGS="-O3 -fopenmp -I ncnn/src -I ncnn/build/src"
g++ $CXXFLAGS nanodet_worker.cpp ncnn/build/src/libncnn.a -o nanodet_worker -pthread
g++ $CXXFLAGS bench_det.cpp ncnn/build/src/libncnn.a -o bench_det -pthread

echo "built: nanodet_worker, bench_det"
echo "next: ./fetch-models.sh, then python3 detectd.py"

