// Bit-for-bit parity harness for patches/x264/*.patch.
// Encodes deterministic 1-thread (CRF + VBV + tight VBV) and 4-thread sliced (CRF,
// plus 4-thread lookahead) sequences exercising keyframes, paint-over CRF shifts,
// non-mod-16 resolutions, and partial/corner/scroll/mixed macroblock damage maps.
//
// Run via bench/x264_parity.sh to verify byte-identical output against stock x264.

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <x264.h>

static uint64_t fnv1a(uint64_t h, const uint8_t *p, size_t n) {
    for (size_t i = 0; i < n; i++) {
        h ^= p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static void run_case(const char *name, int w, int h, int threads, int lookahead_threads,
                     int max_kbps, int mode) {
    x264_param_t param;
    x264_param_default_preset(&param, "ultrafast", "zerolatency");
    param.i_width = w;
    param.i_height = h;
    param.i_csp = X264_CSP_I420;
    param.i_fps_num = 60;
    param.i_fps_den = 1;
    param.i_timebase_num = 1;
    param.i_timebase_den = 1000;
    param.b_vfr_input = 0;
    param.b_deterministic = 1;
    param.i_threads = threads;
    param.i_lookahead_threads = lookahead_threads;
    param.b_sliced_threads = threads > 1;
    param.i_slice_count = threads;
    param.i_keyint_max = X264_KEYINT_MAX_INFINITE;
    param.i_keyint_min = 1;
    param.i_scenecut_threshold = 0;
    param.b_intra_refresh = 0;
    param.i_bframe = 0;
    param.b_annexb = 1;
    param.b_repeat_headers = 1;
    param.b_aud = 0;
    param.i_log_level = X264_LOG_ERROR;
    param.rc.i_rc_method = X264_RC_CRF;
    param.rc.f_rf_constant = 24.0f;
    param.rc.i_lookahead = 0;
    param.analyse.i_me_method = X264_ME_UMH;
    param.analyse.i_me_range = 64;
    param.analyse.b_mb_info = 1;
    param.i_sync_lookahead = 0;
    param.rc.b_mb_tree = 0;
    if (max_kbps > 0) {
        param.rc.i_vbv_max_bitrate = max_kbps;
        param.rc.i_vbv_buffer_size = (max_kbps * 5 + 239) / 240;
    }
    x264_param_apply_profile(&param, "high");

    x264_t *enc = x264_encoder_open(&param);
    if (!enc) {
        fprintf(stderr, "x264_encoder_open failed for %s\n", name);
        exit(1);
    }

    int mb_w = (w + 15) / 16;
    int mb_h = (h + 15) / 16;
    int mbs = mb_w * mb_h;
    int cw = (w + 1) / 2;
    int ch = (h + 1) / 2;
    uint8_t *y = malloc((size_t)w * h);
    uint8_t *u = malloc((size_t)cw * ch);
    uint8_t *v = malloc((size_t)cw * ch);
    uint8_t *info = malloc((size_t)mbs);
    if (!y || !u || !v || !info) {
        fprintf(stderr, "malloc failed\n");
        exit(1);
    }

    for (int r = 0; r < h; r++)
        for (int c = 0; c < w; c++)
            y[r * w + c] = (uint8_t)((c * 3 + r * 5) ^ ((c / 16) * 17));
    memset(u, 128, (size_t)cw * ch);
    memset(v, 128, (size_t)cw * ch);

    x264_picture_t pic, pic_out;
    x264_picture_init(&pic);
    pic.img.i_csp = X264_CSP_I420;
    pic.img.i_plane = 3;
    pic.img.plane[0] = y;
    pic.img.plane[1] = u;
    pic.img.plane[2] = v;
    pic.img.i_stride[0] = w;
    pic.img.i_stride[1] = cw;
    pic.img.i_stride[2] = cw;

    uint64_t hash = 14695981039346656037ULL;
    size_t total_bytes = 0;
    double t0 = 0;
    int nframes = 80;
    for (int f = 0; f < nframes; f++) {
        if (f == 10) t0 = now_ms();
        memset(info, X264_MBINFO_CONSTANT, (size_t)mbs);
        int force_idr = (f == 0 || f == 45);
        if (f == 30) {
            param.rc.f_rf_constant = 16.0f;
            x264_encoder_reconfig(enc, &param);
        } else if (f == 33) {
            param.rc.f_rf_constant = 24.0f;
            x264_encoder_reconfig(enc, &param);
        }

        if (mode == 0) {
            int x0 = (100 + (f % 5) * 16) % (w - 256);
            int y0 = (100 + (f % 3) * 16) % (h - 256);
            for (int r = y0; r < y0 + 256; r++)
                for (int c = x0; c < x0 + 256; c++)
                    y[r * w + c] = (uint8_t)((c + r * 3 + f * 13) & 0xff);
            for (int ry = y0 / 16; ry < (y0 + 256 + 15) / 16; ry++)
                for (int rx = x0 / 16; rx < (x0 + 256 + 15) / 16; rx++)
                    info[ry * mb_w + rx] = 0;
        } else if (mode == 1) {
            int boxes[2][4] = {{0, 0, 256, 160}, {w - 256, h - 160, w, h}};
            for (int b = 0; b < 2; b++) {
                for (int r = boxes[b][1]; r < boxes[b][3]; r++)
                    for (int c = boxes[b][0]; c < boxes[b][2]; c++)
                        y[r * w + c] = (uint8_t)((c * 7 + r + f * 19 + b * 55) & 0xff);
                for (int ry = boxes[b][1] / 16; ry < (boxes[b][3] + 15) / 16; ry++)
                    for (int rx = boxes[b][0] / 16; rx < (boxes[b][2] + 15) / 16; rx++)
                        info[ry * mb_w + rx] = 0;
            }
        } else if (mode == 2) {
            int x0 = 128, y0 = 64;
            int bw = (w * 3 / 4) & ~15, bh = (h * 3 / 4) & ~15;
            for (int r = y0; r < y0 + bh; r++)
                for (int c = x0; c < x0 + bw; c++)
                    y[r * w + c] = (uint8_t)(((c / 7) ^ ((r + f * 8) / 11)) * 37);
            for (int ry = y0 / 16; ry < (y0 + bh + 15) / 16; ry++)
                for (int rx = x0 / 16; rx < (x0 + bw + 15) / 16; rx++)
                    info[ry * mb_w + rx] = 0;
        } else {
            // Mode 3: alternates full-screen changes with partial changes to exercise
            // transitions between all-changed rows and skipped rows.
            if (f % 3 == 0) {
                for (int r = 0; r < h; r++)
                    for (int c = 0; c < w; c++)
                        y[r * w + c] = (uint8_t)(((c * 5 + r * 3 + f * 17) ^ (r >> 3)) & 0xff);
                memset(info, 0, (size_t)mbs);
            } else {
                int x0 = 64, y0 = 48;
                for (int r = y0; r < y0 + 160; r++)
                    for (int c = x0; c < x0 + 256; c++)
                        y[r * w + c] = (uint8_t)((c * 3 + r * 7 + f * 29) & 0xff);
                for (int ry = y0 / 16; ry < (y0 + 160 + 15) / 16; ry++)
                    for (int rx = x0 / 16; rx < (x0 + 256 + 15) / 16; rx++)
                        info[ry * mb_w + rx] = 0;
            }
        }

        pic.i_type = force_idr ? X264_TYPE_IDR : X264_TYPE_AUTO;
        pic.i_pts = f * 16;
        pic.prop.mb_info = force_idr ? NULL : info;
        pic.prop.mb_info_free = NULL;

        x264_nal_t *nals = NULL;
        int nnal = 0;
        int sz = x264_encoder_encode(enc, &nals, &nnal, &pic, &pic_out);
        if (sz < 0) {
            fprintf(stderr, "x264_encoder_encode failed on frame %d of %s\n", f, name);
            exit(1);
        }
        if (sz > 0) {
            hash = fnv1a(hash, nals[0].p_payload, (size_t)sz);
            total_bytes += (size_t)sz;
        }
    }

    double ms = (now_ms() - t0) / (nframes - 10);
    printf("%-24s %4dx%-4d %dt la=%d vbv=%-5d hash=%016llx bytes=%-8zu %.3f ms/f\n",
           name, w, h, threads, lookahead_threads, max_kbps,
           (unsigned long long)hash, total_bytes, ms);

    x264_encoder_close(enc);
    free(y);
    free(u);
    free(v);
    free(info);
}

int main(void) {
    // 1-thread deterministic cases (CRF, VBV, tight VBV, non-mod-16, mixed full+partial)
    run_case("small_crf_1t", 2560, 1600, 1, 0, 0, 0);
    run_case("small_vbv_1t", 2560, 1600, 1, 0, 30000, 0);
    run_case("small_tight_1t", 2560, 1600, 1, 0, 2000, 0);
    run_case("corners_vbv_1t", 1366, 770, 1, 0, 10000, 1);
    run_case("scroll_vbv_1t", 1920, 1080, 1, 0, 15000, 2);
    run_case("mixed_vbv_1t", 1366, 770, 1, 0, 15000, 3);

    // 4-thread sliced deterministic cases (VBV off: stock x264's cross-slice VBV
    // estimation is unsynchronized and nondeterministic even without our patches).
    run_case("small_crf_4t_sliced", 2560, 1600, 4, 0, 0, 0);
    run_case("corners_crf_4t_sliced", 2560, 1600, 4, 0, 0, 1);
    run_case("scroll_crf_4t_sliced", 2560, 1600, 4, 0, 0, 2);
    run_case("1366_crf_4t_sliced", 1366, 770, 4, 0, 0, 1);
    run_case("mixed_crf_4t_sliced", 1366, 770, 4, 0, 0, 3);
    run_case("small_crf_4t_la4", 2560, 1600, 4, 4, 0, 0);
    run_case("corners_crf_4t_la4", 2560, 1600, 4, 4, 0, 1);
    return 0;
}
