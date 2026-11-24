// tools/vision/own/own_reader.cpp - see own_reader.h
#include "own_reader.h"

#include "cpu_caps.h"
#include "vit_cpu.h"
#include "vit_ref.h"
#ifdef STRATA_VIT_GPU
#include "vit_gpu.h"
#endif

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <iostream>
#include <memory>
#include <thread>

#include <fstream>

namespace strata_vit {

namespace {

// "ENC <image> <out>": the image path ends at the last space before the output path (a path of the image may hold spaces)
bool parse_enc(const std::string& line, std::string& img, std::string& out) {
    if (line.rfind("ENC ", 0) != 0) return false;
    const std::string rest = line.substr(4);
    const size_t sp = rest.rfind(' ');
    if (sp == std::string::npos || sp == 0) return false;
    img = rest.substr(0, sp);
    out = rest.substr(sp + 1);
    return !img.empty() && !out.empty();
}

// [local_ext] "VIDF <manifest> <out>": Form-B 3D video from a manifest file listing one frame path per line.
bool parse_vidf(const std::string& line, std::string& list_path, std::string& out) {
    if (line.rfind("VIDF ", 0) != 0) return false;
    const std::string rest = line.substr(5);
    const size_t sp = rest.rfind(' ');
    if (sp == std::string::npos || sp == 0) return false;
    list_path = rest.substr(0, sp);
    out = rest.substr(sp + 1);
    return !list_path.empty() && !out.empty();
}

bool prepare_image_fixed(const ImageU8& src, const VitGeometry& g, Size2 target, PreparedImage& out, std::string& err) {
    if (src.w <= 0 || src.h <= 0 || src.rgb.size() != (size_t) src.w * src.h * 3) { err = "the picture is empty"; return false; }
    ImageU8 r;
    resize_pad_ceil(src, r, target);
    out.w = target.w;
    out.h = target.h;
    const size_t n = (size_t) target.w * target.h;
    out.chw.resize(3 * n);
    for (size_t i = 0; i < n; ++i)
        for (int c = 0; c < 3; ++c) out.chw[c * n + i] = ((float) r.rgb[i * 3 + c] / 255.0f - g.mean[c]) / g.stdv[c];
    return true;
}

}  // namespace

bool own_reader_inject_failure(const char* point) {
    const char* v = std::getenv("STRATA_VIT_TEST_FAIL");
    return v && point && std::string(v) == point;
}

int own_reader_run(const OwnReaderOptions& o) {
    using clock = std::chrono::steady_clock;
    const auto load_t0 = clock::now();
    // every return before READY goes through here: an "ERR ..." line (the server then starts the CPU reader where this was the GPU one)
    auto fail = [](const std::string& msg, int code) {
        std::printf("ERR %s\n", msg.c_str());
        std::fflush(stdout);
        return code;
    };
    const std::string injected = " (injected for a test: STRATA_VIT_TEST_FAIL)";
#ifndef STRATA_VIT_GPU
    if (o.gpu) return fail("this build has no GPU backend for the own tower", 3);
#endif
    Gguf gg;
    VitGeometry geo;
    std::string err;
    if (!gg.open(o.mmproj, err) || !vit_geometry_from_gguf(gg, geo, err) || !vit_geometry_supported(geo, err))
        return fail("cannot load the vision encoder " + o.mmproj + " (" + err + ")", 1);
    int threads = o.threads;
    std::unique_ptr<VitRef> cpu;
    std::unique_ptr<VitCpu> fast;
#ifdef STRATA_VIT_GPU
    std::unique_ptr<VitGpu> gpu;
    if (o.gpu) {
        std::string why;
        if (geo.head_dim > kVitGpuMaxHeadDim)
            return fail("this picture reader file has attention heads of size " + std::to_string(geo.head_dim) + "; the GPU picture reader handles up to " +
                            std::to_string(kVitGpuMaxHeadDim) + " (the CPU picture reader reads it)", 1);
        if (own_reader_inject_failure("gpu")) return fail("this picture reader found no GPU" + injected, 3);
        if (!VitGpu::available(why)) return fail("this picture reader found no GPU (" + why + ")", 3);
        gpu.reset(new VitGpu());
        // buffers for the warm-up picture below (2048 x 2048: 4,096 tokens at most, fewer under a lower limit): claimed now, before READY.  A larger limit
        // (the app allows up to 16,384 image tokens) grows them when such a picture comes: slower for that picture, never an error.
        const int tokens = std::min(o.max_tokens > 0 ? o.max_tokens : geo.max_tokens, 4096);
        if (!gpu->load(gg, geo, 0, tokens * 4, err)) return fail("cannot load the vision encoder " + o.mmproj + " (" + err + ")", 1);
        if (own_reader_inject_failure("load")) return fail("cannot load the vision encoder " + o.mmproj + injected, 1);   // after the load: its memory is freed on return
    }
#endif
    if (!o.gpu) {
        // the CPU path of the own tower is the fast tower (VitCpu); STRATA_VIT_CPU=ref selects the float32 reference (VitRef: the oracle, for tests)
        const char* sel = std::getenv("STRATA_VIT_CPU");
        if (!(sel && std::string(sel) == "ref")) {
            fast.reset(new VitCpu());
            if (!fast->load(gg, geo, err)) return fail("cannot load the vision encoder " + o.mmproj + " (" + err + ")", 1);
        } else {
            cpu.reset(new VitRef());
            if (!cpu->load(gg, geo, err)) return fail("cannot load the vision encoder " + o.mmproj + " (" + err + ")", 1);
        }
        if (own_reader_inject_failure("load")) return fail("cannot load the vision encoder " + o.mmproj + injected, 1);
        if (threads <= 0) threads = (int) std::max(1u, std::min(16u, std::thread::hardware_concurrency() / 2));
    }
    std::fprintf(stderr, "strata-vision: own tower (%s, %d layers, width %d) loaded in %.1f s, %s\n", geo.projector.c_str(), geo.layers, geo.width,
                 std::chrono::duration<double>(clock::now() - load_t0).count(), o.gpu ? "on the GPU" : ("on the CPU, " + std::to_string(threads) + " threads").c_str());
    auto encode = [&](const PreparedImage& prep, std::vector<float>& rows, int& nx, int& ny, std::string& e) {
#ifdef STRATA_VIT_GPU
        if (gpu) return gpu->encode(prep, rows, nx, ny, e);
#endif
        if (fast) return fast->encode(prep, threads, rows, nx, ny, e);
        return cpu->encode(prep, threads, rows, nx, ny, e);
    };
    auto encode_pair = [&](const PreparedImage& p0, const PreparedImage& p1, std::vector<float>& rows, int& nx, int& ny, std::string& e) {
#ifdef STRATA_VIT_GPU
        if (gpu) return gpu->encode_pair(p0, p1, rows, nx, ny, e);
#endif
        if (fast) return fast->encode_pair(p0, p1, threads, rows, nx, ny, e);
        return cpu->encode(p0, threads, rows, nx, ny, e);
    };
#ifdef STRATA_VIT_GPU
    if (gpu) {   // warm up at the largest picture before READY: the work buffers are taken now, not at the first real picture
        const auto w0 = clock::now();
        ImageU8 gray;
        gray.w = gray.h = 2048;
        gray.rgb.assign((size_t) 2048 * 2048 * 3, 128);
        PreparedImage wp;
        std::vector<float> rows;
        int nx = 0, ny = 0;
        err.clear();
        if (own_reader_inject_failure("warmup")) err = "out of GPU memory" + injected;
        if (err.empty() && prepare_image(gray, geo, o.min_tokens, o.max_tokens, wp, err) && encode(wp, rows, nx, ny, err))
            std::fprintf(stderr, "strata-vision: warmed up at %d image tokens in %.1f s, %.0f MiB of GPU memory\n", nx * ny,
                         std::chrono::duration<double>(clock::now() - w0).count(), (double) gpu->device_bytes() / 1048576.0);
        else
            return fail("the vision encoder failed its warm-up (" + err + ")", 1);
    }
#endif
    std::printf("READY %d own\n", geo.out_dim);   // the third word names the reader (a server reads only the start: "READY")
    std::fflush(stdout);

    std::string line;
    while (std::getline(std::cin, line)) {
        while (!line.empty() && (line.back() == '\r' || line.back() == '\n')) line.pop_back();
        if (line == "QUIT") break;
        {   // [local_ext] Form-B native video: VIDF <manifest_file> <output> -> SVE2 (3D temporal pairs + (t,h,w) coords)
            std::string list_path, outv;
            if (parse_vidf(line, list_path, outv)) {
                const auto t0 = clock::now();
                std::string verr;
                std::vector<std::string> fpaths;
                {
                    std::ifstream lf(list_path);
                    if (!lf) verr = "cannot open video frame list " + list_path;
                    std::string fl;
                    while (verr.empty() && std::getline(lf, fl)) {
                        while (!fl.empty() && (fl.back() == '\r' || fl.back() == '\n')) fl.pop_back();
                        if (!fl.empty()) fpaths.push_back(fl);
                    }
                }
                if (verr.empty() && fpaths.empty()) verr = "video frame list is empty";
                std::vector<float> vrows;
                std::vector<int32_t> vpos;
                int vnx = 0, vny = 0;
                Size2 fixed_sz{0, 0};
                const size_t nf = fpaths.size();
                const size_t npairs = (nf + 1) / 2;
                for (size_t k = 0; k < npairs && verr.empty(); ++k) {
                    const size_t i0 = k * 2, i1 = std::min(k * 2 + 1, nf - 1);
                    ImageU8 s0, s1;
                    PreparedImage p0, p1;
                    if (!image_load_file(fpaths[i0], s0, verr)) break;
                    if (fixed_sz.w == 0) {
                        if (!prepare_image(s0, geo, o.min_tokens, o.max_tokens, p0, verr)) break;
                        fixed_sz = {p0.w, p0.h};
                    } else if (!prepare_image_fixed(s0, geo, fixed_sz, p0, verr)) break;
                    if (i1 == i0) {
                        p1 = p0;
                    } else {
                        if (!image_load_file(fpaths[i1], s1, verr)) break;
                        if (!prepare_image_fixed(s1, geo, fixed_sz, p1, verr)) break;
                    }
                    std::vector<float> slice;
                    int sx = 0, sy = 0;
                    if (!encode_pair(p0, p1, slice, sx, sy, verr)) break;
                    if (vnx == 0) { vnx = sx; vny = sy; }
                    const int nt = sx * sy;
                    vrows.insert(vrows.end(), slice.begin(), slice.end());
                    for (int j = 0; j < nt; ++j) {
                        vpos.push_back((int32_t) k);
                        vpos.push_back((int32_t) (j / sx));
                        vpos.push_back((int32_t) (j % sx));
                    }
                }
                const int64_t vn = (int64_t) vrows.size() / geo.out_dim;
                if (verr.empty() && vn > 0) {
                    FILE* vf = std::fopen(outv.c_str(), "wb");
                    if (!vf) verr = "cannot write " + outv;
                    if (vf) {
                        const int32_t vhdr[6] = {0x32455653, (int32_t) vn, (int32_t) vnx, (int32_t) vny, geo.out_dim, (int32_t) nf};
                        const bool ok = std::fwrite(vhdr, sizeof vhdr, 1, vf) == 1 &&
                                        std::fwrite(vrows.data(), sizeof(float) * (size_t) geo.out_dim, (size_t) vn, vf) == (size_t) vn &&
                                        std::fwrite(vpos.data(), sizeof(int32_t) * 3, (size_t) vn, vf) == (size_t) vn;
                        std::fclose(vf);
                        if (!ok) verr = "short write to " + outv;
                    }
                }
                const double ms = std::chrono::duration<double, std::milli>(clock::now() - t0).count();
                if (verr.empty()) std::printf("VOK %lld %lld %d %d %.0f\n", (long long) vn, (long long) nf, vnx, vny, ms);
                else std::printf("ERR %s\n", verr.c_str());
                std::fflush(stdout);
                continue;
            }
        }
        std::string img, out;
        if (!parse_enc(line, img, out)) { std::printf("ERR expected: ENC <image> <output>\n"); std::fflush(stdout); continue; }
        const auto t0 = clock::now();
        ImageU8 src;
        PreparedImage prep;
        if (!image_load_file(img, src, err)) { std::printf("ERR cannot read the image %s\n", img.c_str()); std::fflush(stdout); continue; }
        if (!prepare_image(src, geo, o.min_tokens, o.max_tokens, prep, err)) { std::printf("ERR the image could not be preprocessed (%s)\n", err.c_str()); std::fflush(stdout); continue; }
        const int n_expect = (prep.w / geo.align()) * (prep.h / geo.align());
        // never silently produce many times the budget (I7, #3690): over the limit (a rounding margin of an eighth) the picture is refused
        if (o.max_tokens > 0 && n_expect > o.max_tokens + o.max_tokens / 8) {
            std::printf("ERR the picture became %d image tokens, over the limit of %d (vision.max_tokens); send a smaller picture or raise the limit\n", n_expect,
                        o.max_tokens);
            std::fflush(stdout);
            continue;
        }
        std::vector<float> rows;
        int nx = 0, ny = 0;
        if (std::getenv("STRATA_VIT_PROF"))
            std::fprintf(stderr, "vit-prof: read + decode + prepare %.2f ms\n", std::chrono::duration<double, std::milli>(clock::now() - t0).count());
        if (!encode(prep, rows, nx, ny, err)) { std::printf("ERR the vision encoder failed (%s)\n", err.c_str()); std::fflush(stdout); continue; }
        const int n = nx * ny;
        FILE* f = std::fopen(out.c_str(), "wb");
        if (!f) { std::printf("ERR cannot write %s\n", out.c_str()); std::fflush(stdout); continue; }
        const int32_t hdr[5] = {0x31455653, n, nx, ny, geo.out_dim};
        const bool ok = std::fwrite(hdr, sizeof hdr, 1, f) == 1 && std::fwrite(rows.data(), sizeof(float) * (size_t) geo.out_dim, (size_t) n, f) == (size_t) n;
        std::fclose(f);
        if (!ok) { std::printf("ERR short write to %s\n", out.c_str()); std::fflush(stdout); continue; }
        const double ms = std::chrono::duration<double, std::milli>(clock::now() - t0).count();
        std::printf("OK %d %d %d %.0f\n", n, nx, ny, ms);
        std::fflush(stdout);
    }
    return 0;
}

}  // namespace strata_vit
