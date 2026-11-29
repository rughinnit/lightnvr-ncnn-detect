// bench_det.cpp - measure pure ncnn forward-pass time for a detector
// usage: bench_det param bin size iters threads input_name output_name [output_name...]
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <algorithm>

#include "net.h"

int main(int argc, char** argv)
{
    if (argc < 8)
    {
        fprintf(stderr, "usage: %s param bin size iters threads input_name output_name [output_name...]\n", argv[0]);
        return -1;
    }

    const char* param = argv[1];
    const char* bin = argv[2];
    int size = atoi(argv[3]);
    int iters = atoi(argv[4]);
    int threads = atoi(argv[5]);
    const char* inname = argv[6];
    int num_out = argc - 7;

    ncnn::Net net;
    net.opt.use_vulkan_compute = false;
    net.opt.num_threads = threads;
    net.opt.use_packing_layout = true;

    if (net.load_param(param) != 0)
    {
        fprintf(stderr, "load_param failed: %s\n", param);
        return -1;
    }
    if (net.load_model(bin) != 0)
    {
        fprintf(stderr, "load_model failed: %s\n", bin);
        return -1;
    }

    ncnn::Mat in(size, size, 3);
    in.fill(0.5f);

    // warmup
    for (int i = 0; i < 2; i++)
    {
        ncnn::Extractor ex = net.create_extractor();
        ex.input(inname, in);
        for (int k = 0; k < num_out; k++)
        {
            ncnn::Mat out;
            ex.extract(argv[7 + k], out);
        }
    }

    double* times = (double*)malloc(sizeof(double) * iters);
    auto t0 = std::chrono::steady_clock::now();
    for (int i = 0; i < iters; i++)
    {
        auto a = std::chrono::steady_clock::now();
        ncnn::Extractor ex = net.create_extractor();
        ex.input(inname, in);
        for (int k = 0; k < num_out; k++)
        {
            ncnn::Mat out;
            ex.extract(argv[7 + k], out);
        }
        auto b = std::chrono::steady_clock::now();
        times[i] = std::chrono::duration<double, std::milli>(b - a).count();
    }
    auto t1 = std::chrono::steady_clock::now();
    double total = std::chrono::duration<double, std::milli>(t1 - t0).count();

    std::sort(times, times + iters);

    printf("%-14s %4dx%-4d thr=%d  avg=%7.1f ms  median=%7.1f ms  max=%7.1f ms  fps=%6.2f\n",
           "result", size, size, threads, total / iters, times[iters / 2], times[iters - 1],
           1000.0 / (total / iters));

    free(times);
    return 0;
}

