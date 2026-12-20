// nanodet_worker.cpp - persistent ncnn detector worker for LightNVR
//
// Protocol: one request per stdin line, "<threshold> <base64-jpeg>".
// One response per stdout line: {"detections":[{label,confidence,x_min,y_min,x_max,y_max},...]}
// Coordinates are normalized 0-1, confidence 0-1, matching the
// light-object-detect wire format used by LightNVR's api detection engine.
//
// usage: nanodet_worker <param> <bin> <threads> [nanodet|nanodet_raw|nanodet_plus|yolo11|yolo11_cam|v380-cctv] [size]
//
// Both models are COCO 80 classes. nanodet runs at 320, yolo11 at 640; both
// letterbox the frame and report boxes in normalized source-frame coordinates.

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cmath>
#include <cfloat>
#include <string>
#include <vector>
#include <algorithm>
#include <iostream>

#include "simpleocv.h"
#include "net.h"

struct Object
{
    float x, y, w, h;
    int label;
    float prob;
};

static const char* class_names[] = {
    "person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck", "boat", "traffic light",
    "fire hydrant", "stop sign", "parking meter", "bench", "bird", "cat", "dog", "horse", "sheep", "cow",
    "elephant", "bear", "zebra", "giraffe", "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
    "skis", "snowboard", "sports ball", "kite", "baseball bat", "baseball glove", "skateboard", "surfboard",
    "tennis racket", "bottle", "wine glass", "cup", "fork", "knife", "spoon", "bowl", "banana", "apple",
    "sandwich", "orange", "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch",
    "potted plant", "bed", "dining table", "toilet", "tv", "laptop", "mouse", "remote", "keyboard", "cell phone",
    "microwave", "oven", "toaster", "sink", "refrigerator", "book", "clock", "vase", "scissors", "teddy bear",
    "hair drier", "toothbrush"
};
// v380-cctv fine-tuned camera model class order. The first four entries match
// the older 4-class export; the expanded export uses all eleven.
static const char* cam_class_names[] = {"car", "potted plant", "motorcycle", "person",
                                        "fence", "truck", "bus", "bicycle", "dog", "cat", "bird"};
static const int num_cam_class_names = 11;
static const int num_class_names = (int)(sizeof(class_names) / sizeof(class_names[0]));

static inline float sigmoid(float x)
{
    return 1.f / (1.f + expf(-x));
}

static inline float intersection_area(const Object& a, const Object& b)
{
    float x0 = std::max(a.x, b.x);
    float y0 = std::max(a.y, b.y);
    float x1 = std::min(a.x + a.w, b.x + b.w);
    float y1 = std::min(a.y + a.h, b.y + b.h);
    if (x1 < x0 || y1 < y0) return 0.f;
    return (x1 - x0) * (y1 - y0);
}

static void qsort_descent_inplace(std::vector<Object>& objects, int left, int right)
{
    int i = left;
    int j = right;
    float p = objects[(left + right) / 2].prob;

    while (i <= j)
    {
        while (objects[i].prob > p) i++;
        while (objects[j].prob < p) j--;
        if (i <= j)
        {
            std::swap(objects[i], objects[j]);
            i++;
            j--;
        }
    }
    if (left < j) qsort_descent_inplace(objects, left, j);
    if (i < right) qsort_descent_inplace(objects, i, right);
}

static void nms_sorted_bboxes(const std::vector<Object>& objects, std::vector<int>& picked, float nms_threshold)
{
    picked.clear();
    const int n = (int)objects.size();
    std::vector<float> areas(n);
    for (int i = 0; i < n; i++)
        areas[i] = objects[i].w * objects[i].h;

    for (int i = 0; i < n; i++)
    {
        const Object& a = objects[i];
        int keep = 1;
        for (int j = 0; j < (int)picked.size(); j++)
        {
            const Object& b = objects[picked[j]];
            float inter_area = intersection_area(a, b);
            float union_area = areas[i] + areas[picked[j]] - inter_area;
            if (union_area > 0.f && inter_area / union_area > nms_threshold)
                keep = 0;
        }
        if (keep) picked.push_back(i);
    }
}

static void softmax_inplace(ncnn::Mat& m)
{
    ncnn::Layer* softmax = ncnn::create_layer("Softmax");
    ncnn::ParamDict pd;
    pd.set(0, 1); // axis
    pd.set(1, 1);
    softmax->load_param(pd);

    ncnn::Option opt;
    opt.num_threads = 1;
    opt.use_packing_layout = false;

    softmax->create_pipeline(opt);
    softmax->forward_inplace(m, opt);
    softmax->destroy_pipeline(opt);
    delete softmax;
}

// ------------------------------------------------------- frame brightness
static float mean_luma(const cv::Mat& bgr)
{
    const int w = bgr.cols;
    const int h = bgr.rows;
    double sum = 0;
    long n = 0;
    for (int y = 0; y < h; y += 4)
    {
        const unsigned char* row = (const unsigned char*)bgr.data + (size_t)y * w * 3;
        for (int x = 0; x < w; x += 4)
        {
            const unsigned char* p = row + x * 3;
            sum += 0.114f * p[0] + 0.587f * p[1] + 0.299f * p[2];
            n++;
        }
    }
    return n ? (float)(sum / n) : 0.f;
}

// linear contrast stretch towards a target mean; used on dark frames only, and
// capped so daylight frames are left untouched
static void stretch_contrast(cv::Mat& bgr, float luma)
{
    if (luma <= 1.f) return;
    float gain = 110.f / luma;
    if (gain > 3.0f) gain = 3.0f;
    if (gain < 1.05f) return;

    const int total = bgr.cols * bgr.rows * 3;
    unsigned char* p = (unsigned char*)bgr.data;
    for (int i = 0; i < total; i++)
    {
        int v = (int)(p[i] * gain + 0.5f);
        p[i] = (unsigned char)(v > 255 ? 255 : v);
    }
}

// ------------------------------------------------------------------ nanodet
static void nanodet_proposals(const ncnn::Mat& cls_pred, const ncnn::Mat& dis_pred, int stride,
                              const ncnn::Mat& in_pad, float prob_threshold, std::vector<Object>& objects)
{
    const int num_grid = cls_pred.h;

    int num_grid_x;
    int num_grid_y;
    if (in_pad.w > in_pad.h)
    {
        num_grid_x = in_pad.w / stride;
        num_grid_y = num_grid / num_grid_x;
    }
    else
    {
        num_grid_y = in_pad.h / stride;
        num_grid_x = num_grid / num_grid_y;
    }

    const int num_class = cls_pred.w;
    const int reg_max_1 = dis_pred.w / 4;

    for (int i = 0; i < num_grid_y; i++)
    {
        for (int j = 0; j < num_grid_x; j++)
        {
            const int idx = i * num_grid_x + j;
            const float* scores = cls_pred.row(idx);

            int label = -1;
            float score = -FLT_MAX;
            for (int k = 0; k < num_class; k++)
            {
                if (scores[k] > score)
                {
                    label = k;
                    score = scores[k];
                }
            }

            if (score >= prob_threshold)
            {
                ncnn::Mat bbox_pred(reg_max_1, 4, (void*)dis_pred.row(idx));
                softmax_inplace(bbox_pred);

                float pred_ltrb[4];
                for (int k = 0; k < 4; k++)
                {
                    float dis = 0.f;
                    const float* row = bbox_pred.row(k);
                    for (int l = 0; l < reg_max_1; l++)
                        dis += l * row[l];
                    pred_ltrb[k] = dis * stride;
                }

                float pb_cx = (j + 0.5f) * stride;
                float pb_cy = (i + 0.5f) * stride;

                Object obj;
                obj.x = pb_cx - pred_ltrb[0];
                obj.y = pb_cy - pred_ltrb[1];
                obj.w = pred_ltrb[0] + pred_ltrb[2];
                obj.h = pred_ltrb[1] + pred_ltrb[3];
                obj.label = label;
                obj.prob = score;
                objects.push_back(obj);
            }
        }
    }
}

// ------------------------------------------------------------------- yolo11
static void yolo11_proposals(const ncnn::Mat& pred, int stride, int in_w, int in_h,
                             float prob_threshold, std::vector<Object>& objects)
{
    const int num_grid_x = in_w / stride;
    const int num_grid_y = in_h / stride;

    const int reg_max_1 = 16;
    const int num_class = pred.w - reg_max_1 * 4;

    for (int y = 0; y < num_grid_y; y++)
    {
        for (int x = 0; x < num_grid_x; x++)
        {
            const ncnn::Mat pred_grid = pred.row_range(y * num_grid_x + x, 1);

            int label = -1;
            float score = -FLT_MAX;
            {
                const ncnn::Mat pred_score = pred_grid.range(reg_max_1 * 4, num_class);
                for (int k = 0; k < num_class; k++)
                {
                    float s = pred_score[k];
                    if (s > score)
                    {
                        label = k;
                        score = s;
                    }
                }
                score = sigmoid(score);
            }

            if (score >= prob_threshold)
            {
                ncnn::Mat pred_bbox = pred_grid.range(0, reg_max_1 * 4).reshape(reg_max_1, 4);
                softmax_inplace(pred_bbox);

                float pred_ltrb[4];
                for (int k = 0; k < 4; k++)
                {
                    float dis = 0.f;
                    const float* row = pred_bbox.row(k);
                    for (int l = 0; l < reg_max_1; l++)
                        dis += l * row[l];
                    pred_ltrb[k] = dis * stride;
                }

                float pb_cx = (x + 0.5f) * stride;
                float pb_cy = (y + 0.5f) * stride;

                Object obj;
                obj.x = pb_cx - pred_ltrb[0];
                obj.y = pb_cy - pred_ltrb[1];
                obj.w = pred_ltrb[0] + pred_ltrb[2];
                obj.h = pred_ltrb[1] + pred_ltrb[3];
                obj.label = label;
                obj.prob = score;
                objects.push_back(obj);
            }
        }
    }
}

// ------------------------------------------------------------ nanodet-plus
// Official combined-head export (nanodet-plus-m_416): input "data", output
// "output" of shape (112, anchors). Each row is 80 sigmoided class scores
// followed by 4 sides x 8 DFL bins, across strides 8/16/32/64.
static void nanodet_plus_proposals(const ncnn::Mat& feats, int in_w, int in_h,
                                   float prob_threshold, std::vector<Object>& objects)
{
    const int num_class = 80;
    const int reg_max_1 = 8;
    const int row_len = num_class + reg_max_1 * 4;
    if (feats.w != row_len || feats.h <= 0) return;

    const int anchors = feats.h;
    const int strides[4] = {8, 16, 32, 64};
    int idx = 0;
    for (int si = 0; si < 4 && idx < anchors; si++)
    {
        const int stride = strides[si];
        const int grid_w = (in_w + stride - 1) / stride;
        const int grid_h = (in_h + stride - 1) / stride;
        for (int gy = 0; gy < grid_h && idx < anchors; gy++)
        {
            for (int gx = 0; gx < grid_w && idx < anchors; gx++, idx++)
            {
                const float* row = feats.row(idx);

                int label = -1;
                float score = -FLT_MAX;
                for (int k = 0; k < num_class; k++)
                {
                    if (row[k] > score)
                    {
                        label = k;
                        score = row[k];
                    }
                }

                if (score >= prob_threshold)
                {
                    ncnn::Mat bbox_pred(reg_max_1, 4, (void*)(row + num_class));
                    softmax_inplace(bbox_pred);

                    float pred_ltrb[4];
                    for (int k = 0; k < 4; k++)
                    {
                        float dis = 0.f;
                        const float* brow = bbox_pred.row(k);
                        for (int l = 0; l < reg_max_1; l++)
                            dis += l * brow[l];
                        pred_ltrb[k] = dis * stride;
                    }

                    const float pb_cx = (gx + 0.5f) * stride;
                    const float pb_cy = (gy + 0.5f) * stride;

                    Object obj;
                    obj.x = pb_cx - pred_ltrb[0];
                    obj.y = pb_cy - pred_ltrb[1];
                    obj.w = pred_ltrb[0] + pred_ltrb[2];
                    obj.h = pred_ltrb[1] + pred_ltrb[3];
                    obj.label = label;
                    obj.prob = score;
                    objects.push_back(obj);
                }
            }
        }
    }
}

// ------------------------------------------------------------ yolo11_cam
// Fine-tuned camera YOLO11n model exported to ncnn with the decode graph
// included (no NMS): out0 is dims=2 w=anchors h=4+classes, rows are
// cx, cy, w, h, score0..score(N-1) in letterboxed input pixels. The number of
// classes is read from the output tensor, so both the 4-class and the expanded
// 11-class export decode with this function.
static void yolo11_cam_proposals(const ncnn::Mat& out, float prob_threshold,
                                 std::vector<Object>& objects)
{
    if (out.dims != 2 || out.h < 5 || out.w <= 0) return;
    const int num_class = out.h - 4;
    const int anchors = out.w;
    const float* rcx = out.row(0);
    const float* rcy = out.row(1);
    const float* rw  = out.row(2);
    const float* rh  = out.row(3);
    for (int i = 0; i < anchors; i++)
    {
        int label = -1;
        float score = -FLT_MAX;
        for (int k = 0; k < num_class; k++)
        {
            const float s = out.row(4 + k)[i];
            if (s > score) { score = s; label = k; }
        }
        if (score < prob_threshold) continue;
        Object obj;
        obj.x = rcx[i] - rw[i] * 0.5f;
        obj.y = rcy[i] - rh[i] * 0.5f;
        obj.w = rw[i];
        obj.h = rh[i];
        obj.label = label;
        obj.prob = score;
        objects.push_back(obj);
    }
}

static const char b64chars[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

static bool base64_decode(const std::string& in, std::vector<unsigned char>& out)
{
    int tbl[256];
    for (int i = 0; i < 256; i++) tbl[i] = -1;
    for (int i = 0; i < 64; i++) tbl[(unsigned char)b64chars[i]] = i;

    out.clear();
    out.reserve(in.size() * 3 / 4 + 4);
    int val = 0, bits = 0;
    for (size_t i = 0; i < in.size(); i++)
    {
        unsigned char c = (unsigned char)in[i];
        if (c == '=') break;
        if (c == '\r' || c == '\n' || c == ' ') continue;
        int d = tbl[c];
        if (d < 0) return false;
        val = (val << 6) | d;
        bits += 6;
        if (bits >= 8)
        {
            bits -= 8;
            out.push_back((unsigned char)((val >> bits) & 0xFF));
        }
    }
    return true;
}

int main(int argc, char** argv)
{
    const char* param_path = argc > 1 ? argv[1] : "nanodet_m.param";
    const char* bin_path = argc > 2 ? argv[2] : "nanodet_m.bin";
    int num_threads = argc > 3 ? atoi(argv[3]) : 2;
    const std::string model = argc > 4 ? argv[4] : "nanodet";
    const bool is_yolo11 = (model == "yolo11");
    const bool is_yolo11_cam = (model == "yolo11_cam" || model == "v380-cctv");
    const bool is_yolo11_any = (is_yolo11 || is_yolo11_cam);
    const bool is_nanodet_plus = (model == "nanodet_plus");
    const bool is_nanodet_raw = (model == "nanodet_raw");

    const int target_size = argc > 5 ? atoi(argv[5])
                                     : (is_yolo11 ? 640
                                        : (is_yolo11_cam ? 416
                                           : (is_nanodet_plus ? 416 : (is_nanodet_raw ? 360 : 320))));
    const float nms_threshold = is_yolo11_any ? 0.45f : 0.5f;
    const int max_stride = 32;

    ncnn::Net net;
    net.opt.use_vulkan_compute = false;
    net.opt.num_threads = num_threads;
    net.opt.use_packing_layout = false;  // measured 7% slower on this SSE2 CPU

    if (net.load_param(param_path) != 0)
    {
        fprintf(stderr, "load_param failed: %s\n", param_path);
        return 1;
    }
    if (net.load_model(bin_path) != 0)
    {
        fprintf(stderr, "load_model failed: %s\n", bin_path);
        return 1;
    }

    fprintf(stderr, "worker ready: %s (%s, %dx%d), threads=%d\n",
            param_path, model.c_str(), is_yolo11_cam ? 416 : target_size,
            is_yolo11_cam ? 256 : target_size, num_threads);

    std::string line;
    while (std::getline(std::cin, line))
    {
        if (line.empty()) continue;

        float requested = 0.4f;
        std::string payload = line;

        size_t sp = line.find(' ');
        if (sp != std::string::npos)
        {
            requested = (float)atof(line.substr(0, sp).c_str());
            payload = line.substr(sp + 1);
        }
        float prob_threshold = requested;

        std::vector<unsigned char> jpeg;
        if (!base64_decode(payload, jpeg) || jpeg.empty())
        {
            printf("{\"error\":\"bad base64\"}\n");
            fflush(stdout);
            continue;
        }

        cv::Mat bgr = cv::imdecode(jpeg, 1);
        if (bgr.empty())
        {
            printf("{\"error\":\"jpeg decode failed\"}\n");
            fflush(stdout);
            continue;
        }

        float luma = mean_luma(bgr);
        const bool night = (luma < 60.f);
        // nanodet_raw is the same graph without automatic contrast stretch:
        // at 360/447 the raw night frame keeps the tree as potted plant while
        // the stretched frame yields the car at 320. The fine-tuned camera
        // model was trained on unmodified frames, so do not stretch for it.
        if (night && !is_nanodet_raw && !is_yolo11_cam) stretch_contrast(bgr, luma);

        // the threshold is LightNVR's decision; use it as sent, only guarding
        // against nonsense values
        prob_threshold = requested;
        if (prob_threshold < 0.01f) prob_threshold = 0.01f;
        if (prob_threshold > 0.99f) prob_threshold = 0.99f;

        int width = bgr.cols;
        int height = bgr.rows;

        int w = width;
        int h = height;
        float scale = 1.f;
        if (is_yolo11_cam)
        {
            // The camera export embeds reshape/output dimensions for a fixed
            // 416x256 input. Fit the frame inside that box and pad the rest.
            const int cam_w = 416;
            const int cam_h = 256;
            const float sx = (float)cam_w / width;
            const float sy = (float)cam_h / height;
            scale = sx < sy ? sx : sy;
            w = std::max(1, (int)(width * scale));
            h = std::max(1, (int)(height * scale));
            if (w > cam_w) w = cam_w;
            if (h > cam_h) h = cam_h;
        }
        else if (w > h)
        {
            scale = (float)target_size / w;
            w = target_size;
            h = (int)(h * scale);
        }
        else
        {
            scale = (float)target_size / h;
            h = target_size;
            w = (int)(w * scale);
        }
        if (w < 1) w = 1;
        if (h < 1) h = 1;

        const int padded_w = is_yolo11_cam ? 416 : (w + max_stride - 1) / max_stride * max_stride;
        const int padded_h = is_yolo11_cam ? 256 : (h + max_stride - 1) / max_stride * max_stride;
        int wpad = padded_w - w;
        int hpad = padded_h - h;

        ncnn::Mat in;
        if (is_yolo11_any)
            in = ncnn::Mat::from_pixels_resize(bgr.data, ncnn::Mat::PIXEL_BGR2RGB, width, height, w, h);
        else
            in = ncnn::Mat::from_pixels_resize(bgr.data, ncnn::Mat::PIXEL_BGR, width, height, w, h);

        const float pad_value = is_yolo11_any ? 114.f : 0.f;
        ncnn::Mat in_pad;
        ncnn::copy_make_border(in, in_pad, hpad / 2, hpad - hpad / 2, wpad / 2, wpad - wpad / 2,
                               ncnn::BORDER_CONSTANT, pad_value);

        if (is_yolo11_any)
        {
            const float norm_vals[3] = {1 / 255.f, 1 / 255.f, 1 / 255.f};
            in_pad.substract_mean_normalize(0, norm_vals);
        }
        else
        {
            const float mean_vals[3] = {103.53f, 116.28f, 123.675f};
            const float norm_vals[3] = {0.017429f, 0.017507f, 0.017125f};
            in_pad.substract_mean_normalize(mean_vals, norm_vals);
        }

        std::vector<Object> proposals;

        if (is_yolo11_any)
        {
            ncnn::Extractor ex = net.create_extractor();
            ex.input("in0", in_pad);
            ncnn::Mat out;
            ex.extract("out0", out);

            if (is_yolo11_cam)
            {
                yolo11_cam_proposals(out, prob_threshold, proposals);
            }
            else
            {
                int offset = 0;
                const int strides[3] = {8, 16, 32};
                for (int s = 0; s < 3; s++)
                {
                    const int grid = (in_pad.w / strides[s]) * (in_pad.h / strides[s]);
                    if (offset + grid > out.h) break;
                    yolo11_proposals(out.row_range(offset, grid), strides[s], in_pad.w, in_pad.h,
                                     prob_threshold, proposals);
                    offset += grid;
                }
            }
        }
        else if (is_nanodet_plus)
        {
            ncnn::Extractor ex = net.create_extractor();
            ex.input("data", in_pad);
            ncnn::Mat out;
            ex.extract("output", out);
            nanodet_plus_proposals(out, in_pad.w, in_pad.h, prob_threshold, proposals);
        }
        else
        {
            ncnn::Extractor ex = net.create_extractor();
            ex.input("input.1", in_pad);

            const int strides[3] = {8, 16, 32};
            const char* cls_names[3] = {"792", "814", "836"};
            const char* dis_names[3] = {"795", "817", "839"};

            for (int s = 0; s < 3; s++)
            {
                ncnn::Mat cls_pred, dis_pred;
                ex.extract(cls_names[s], cls_pred);
                ex.extract(dis_names[s], dis_pred);
                nanodet_proposals(cls_pred, dis_pred, strides[s], in_pad, prob_threshold, proposals);
            }
        }

        if (!proposals.empty())
            qsort_descent_inplace(proposals, 0, (int)proposals.size() - 1);

        std::vector<int> picked;
        nms_sorted_bboxes(proposals, picked, nms_threshold);

        printf("{\"detections\":[");
        int written = 0;
        for (size_t i = 0; i < picked.size(); i++)
        {
            const Object& obj = proposals[picked[i]];
            float x0 = (obj.x - wpad / 2.f) / (float)w;
            float y0 = (obj.y - hpad / 2.f) / (float)h;
            float x1 = (obj.x + obj.w - wpad / 2.f) / (float)w;
            float y1 = (obj.y + obj.h - hpad / 2.f) / (float)h;

            x0 = std::max(0.f, std::min(1.f, x0));
            y0 = std::max(0.f, std::min(1.f, y0));
            x1 = std::max(0.f, std::min(1.f, x1));
            y1 = std::max(0.f, std::min(1.f, y1));
            if (x1 <= x0 || y1 <= y0) continue;

            const char* label;
            if (is_yolo11_cam)
                label = (obj.label >= 0 && obj.label < num_cam_class_names) ? cam_class_names[obj.label] : "object";
            else
                label = (obj.label >= 0 && obj.label < num_class_names) ? class_names[obj.label] : "object";
            printf("%s{\"label\":\"%s\",\"confidence\":%.4f,\"x_min\":%.5f,\"y_min\":%.5f,\"x_max\":%.5f,\"y_max\":%.5f}",
                   written ? "," : "", label, obj.prob, x0, y0, x1, y1);
            written++;
        }
        printf("],\"night\":%s,\"threshold\":%.3f}\n",
               night ? "true" : "false", prob_threshold);
        fflush(stdout);
    }

    return 0;
}

