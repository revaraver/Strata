// engine/src/inkling2/cuda/ink_cuda_backend.cu - InkBackend CUDA Plugin for `strata-inkling` (sm_70..sm_121a)
//
// MIT License
// Copyright (c) 2026 Niko1221 and the Strata contributors
#include "ink_backend.h"
#include "ink_batch.h"
#include "ink_manifest.h"

#include "ink_cuda.cuh"
#include "ink_dspark.cuh"
#include "ink_runner.cuh"
#include "ink_spec.cuh"
#include "ink_vision_cuda.cuh"
#include "strata/core/volta_forever.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace strata::ink {

// Copy 1 slot's 48-visit ShortConv state [48 x 3 x 6656] <-> snapshot buffer (2.5 us on GDDR7!)
__global__ void __launch_bounds__(256) k_ink_sconv_slot_copy(
    float* const* __restrict__ sconv_pools,  // [48]
    float* __restrict__ snap_buf,            // [48, 3 * 6656]
    int slot,
    int max_slots,
    bool to_snap) {
    const int v = blockIdx.x;
    const int strm = blockIdx.y;
    const int tid = threadIdx.x;
    if (v >= kInkVisits || strm >= 4) return;
    constexpr int c_off[4] = {0, kInkKVDim, 2 * kInkKVDim, 2 * kInkKVDim + kInkHidden};
    constexpr int c_len[4] = {kInkKVDim, kInkKVDim, kInkHidden, kInkHidden};
    const int ch_off = c_off[strm];
    const int C = c_len[strm];

    float* slot_h = sconv_pools[v] + (size_t)ch_off * 3 * max_slots + (size_t)slot * 3 * C;
    float* snap_h = snap_buf + (size_t)v * 3 * kInkSconvCh + (size_t)ch_off * 3;
    const int n = 3 * C;
    if (to_snap) {
        for (int i = tid; i < n; i += 256) snap_h[i] = slot_h[i];
    } else {
        for (int i = tid; i < n; i += 256) slot_h[i] = snap_h[i];
    }
}

// Gather selected hidden rows d_h_norm[idx[k], 2304] -> d_h_sel[k, 2304]
__global__ void __launch_bounds__(256) k_ink_gather_rows(
    const float* __restrict__ src,
    const int32_t* __restrict__ idx,
    float* __restrict__ dst,
    int n_sel) {
    const int k = blockIdx.x;
    if (k >= n_sel) return;
    const int row = idx[k];
    const float4* s4 = reinterpret_cast<const float4*>(src + (size_t)row * kInkHidden);
    float4* d4 = reinterpret_cast<float4*>(dst + (size_t)k * kInkHidden);
    for (int i = threadIdx.x; i < (kInkHidden / 4); i += 256) d4[i] = s4[i];
}

}  // namespace strata::ink

namespace ink2 {

class InkCudaBackend final : public InkBackend {
public:
    ~InkCudaBackend() override { cleanup(); }

    const char* backend_name() const noexcept override {
        return model_.ls_active ? "cuda-ls" : (model_.ep2_active ? "cuda-ep2" : "cuda");
    }

    int effective_max_ctx() const override { return initialized_ ? eff_max_ctx_ : 0; }

    bool dspark_ready() const override { return initialized_ && dspark_ && dspark_->ready; }

    std::string device_info() const override { return dev_info_; }

    // Elastic on-demand GPU Vision ViT (23-layer BF16 TC2 CUDA ViT, ~640 MiB weights):
    // Loads lazily on first image, runs in ~50-150ms, and unloads immediately (idle_s=0) or after idle_s seconds.
    bool encode_image(const ImageRec& img, std::vector<float>& out_embeds, std::string& err) override {
        if (!initialized_ || !vit_planned_ || vit_path_.empty()) return false;
        cudaSetDevice(gpu_id_);
        if (!vit_) vit_ = std::make_unique<strata::ink::InkVisionCuda>();
        if (!vit_->loaded()) {
            const double t0 = strata::ink::now_s();
            if (!vit_->load(vit_path_, gpu_id_, err)) {
                std::fprintf(stderr, "[InkCUDA] GPU vision load failed (%s); falling back to CPU\n", err.c_str());
                vit_->release();
                return false;
            }
            std::fprintf(stderr, "[InkCUDA] GPU vision loaded: %.0f MiB in %.2f s (%s)\n",
                         (double)vit_->weight_bytes() / 1048576.0,
                         strata::ink::now_s() - t0,
                         vit_->precision() == strata::ink::VitPrec::TC2 ? "BF16 TC2" :
                         (vit_->precision() == strata::ink::VitPrec::BF16 ? "BF16" : "FP32"));
        }
        const bool ok = vit_->encode(img, out_embeds, err);
        vit_last_ = std::chrono::steady_clock::now();
        if (ok) {
            std::fprintf(stderr, "[InkCUDA] GPU vision encoded %dx%d -> %d tok in %.1f ms (act=%.0f MiB freed)\n",
                         img.orig_w, img.orig_h, img.num_lm_tokens(), vit_->last_encode_ms(),
                         (double)vit_->last_act_bytes() / 1048576.0);
        } else {
            std::fprintf(stderr, "[InkCUDA] GPU vision encode failed (%s); releasing & falling back to CPU\n", err.c_str());
            vit_->release();
        }
        return ok;
    }

    bool vision_loaded() const override { return vit_ && vit_->loaded(); }

    void unload_vision(const char* reason = nullptr) override {
        if (!vit_ || !vit_->loaded()) return;
        const double mib = (double)vit_->weight_bytes() / 1048576.0;
        vit_->release();
        std::fprintf(stderr, "[InkCUDA] GPU vision unloaded (%s, %.0f MiB freed)\n",
                     reason ? reason : "requested", mib);
    }

    void set_vision_idle_s(double sec) override {
        vit_idle_s_ = std::max(0.0, sec);
    }

    double vision_idle_s() const override { return vit_idle_s_; }

    int idle_release_in_ms() const override {
        if (!vit_ || !vit_->loaded()) return -1;
        if (vit_idle_s_ <= 0.0) return 0;
        const double elapsed_ms = std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - vit_last_).count();
        const double left = vit_idle_s_ * 1000.0 - elapsed_ms;
        return left <= 0.0 ? 0 : (int)left + 1;
    }

    void idle_release() override {
        if (!vit_ || !vit_->loaded()) return;
        char buf[64];
        std::snprintf(buf, sizeof(buf), "idle %.0fs", vit_idle_s_);
        unload_vision(buf);
    }

    BackendStats stats() const override {
        BackendStats st{};
        if (initialized_) {
            st.vram_experts_loaded = model_.n_vram_experts + model_.n_peer_experts;
            st.ram_experts_loaded  = model_.n_host_experts;
            st.total_experts       = model_.n_vram_experts + model_.n_peer_experts + model_.n_host_experts;
            size_t vf = 0, vt = 0;
            if (cudaMemGetInfo(&vf, &vt) == cudaSuccess) {
                st.vram_total_bytes = vt;
                st.vram_used_bytes  = vt - vf;
            }
            st.max_slots = max_slots_;
            int act = 0;
            for (bool a : slot_alloc_) if (a) ++act;
            st.active_slots = act;
            st.kv_dtype = kv_dtype_;
        }
        return st;
    }

    bool init(const InkModelFile& mf, const BackendOpts& opts, std::string& err) override {
        cleanup();
        int n_dev = 0;
        cudaError_t ce = cudaGetDeviceCount(&n_dev);
        if (ce != cudaSuccess || n_dev <= 0) {
            err = std::string("cudaGetDeviceCount failed: ") + cudaGetErrorString(ce);
            return false;
        }
        // Resolve primary + optional multi-GPU list (up to 4 GPUs!) from opts.gpu_ids / opts.gpu_index / opts.gpus
        gpu_id_ = (opts.gpu_index >= 0 && opts.gpu_index < n_dev) ? opts.gpu_index : 0;
        std::vector<int> all_gpus;
        if (!opts.gpu_ids.empty()) {
            for (int g : opts.gpu_ids) {
                if (g >= 0 && g < n_dev && std::find(all_gpus.begin(), all_gpus.end(), g) == all_gpus.end() && all_gpus.size() < 4) {
                    all_gpus.push_back(g);
                }
            }
            if (!all_gpus.empty()) gpu_id_ = all_gpus[0];
        } else if (opts.gpus >= 2 && n_dev >= 2) {
            const int want = std::min(std::min(opts.gpus, n_dev), 4);
            all_gpus.push_back(gpu_id_);
            for (int g = 0; g < n_dev && (int)all_gpus.size() < want; ++g) {
                if (g != gpu_id_) all_gpus.push_back(g);
            }
        } else {
            all_gpus.push_back(gpu_id_);
        }
        const int peer_gpu_id = (all_gpus.size() >= 2) ? all_gpus[1] : -1;

        ce = cudaSetDevice(gpu_id_);
        if (ce != cudaSuccess) {
            err = std::string("cudaSetDevice failed: ") + cudaGetErrorString(ce);
            return false;
        }
        cudaDeviceProp prop{};
        ce = cudaGetDeviceProperties(&prop, gpu_id_);
        if (ce != cudaSuccess) {
            err = std::string("cudaGetDeviceProperties failed: ") + cudaGetErrorString(ce);
            return false;
        }
        const int sm_cc = prop.major * 10 + prop.minor;

        // Compute exact minimum KV + ShortConv + workspace headroom BEFORE pinning experts!
        // Keep lossless FP16 KV as default when Host KV Offload handles capacity (#552)!
        max_slots_ = std::max(1, std::min(kMaxParallelSlots, opts.parallel));
        const int kv_offload_mode = (opts.kv_offload == "on") ? 1 : ((opts.kv_offload == "off") ? -1 : 0);
        kv_dtype_ = opts.kv_dtype;
        if (opts.kv_dtype_auto) {
            if (max_slots_ >= 16) {
                kv_dtype_ = KvDtype::FP8_E4M3;
            } else if (kv_offload_mode < 0) {
                if (prop.totalGlobalMem <= (13ull << 30)) {
                    kv_dtype_ = KvDtype::FP8_E4M3;
                } else if (sm_cc >= 89 && opts.max_ctx > 16384 && prop.totalGlobalMem < (40ull << 30)) {
                    kv_dtype_ = KvDtype::FP8_E4M3;
                }
            }
        }
        auto map_kvd = [](KvDtype d) -> strata::ink::InkKvDtype {
            if (d == KvDtype::FP8_E4M3) return strata::ink::InkKvDtype::FP8;
            if (d == KvDtype::K8V8)     return strata::ink::InkKvDtype::K8V8;
            if (d == KvDtype::K8V4)     return strata::ink::InkKvDtype::K8V4;
            return strata::ink::InkKvDtype::FP16;
        };
        const auto cuda_kvd = map_kvd(kv_dtype_);

        const int eff_chunk = std::max(64, opts.chunk);
        const size_t swa_r = (max_slots_ >= 16) ? (size_t)(strata::ink::kInkSwaWin + 32)
                                                : (size_t)(strata::ink::kInkSwaWin + std::max(eff_chunk, 64));
        const size_t per_visit_pos = strata::ink::InkCudaRunner::kv_bytes_per_visit_pos(cuda_kvd);
        const int init_glob = (kv_offload_mode == 1)
            ? 0
            : ((kv_offload_mode == 0 && prop.totalGlobalMem <= (13ull << 30))
                ? std::min(std::max(256, opts.max_ctx), 2048)
                : std::max(256, std::min(std::max(256, opts.max_ctx), (max_slots_ == 1) ? 8192 : 4096)));
        const size_t min_kv_bytes = (size_t)40 * max_slots_ * swa_r * per_visit_pos
                                  + (size_t)strata::ink::kInkVisits * max_slots_ * 3 * strata::ink::kInkSconvCh * 4
                                  + (size_t)8 * max_slots_ * init_glob * per_visit_pos;
        // Include O(1) prefill ws (~114 MiB) + compact DSpark (~160 MiB) + activation ws (WDDM floor added inside loader!)
        const size_t ws_pad = (max_slots_ >= 8) ? (1280ull << 20)
                            : ((prop.totalGlobalMem >= (20ull << 30)) ? (960ull << 20)
                             : (prop.totalGlobalMem <= (13ull << 30)) ? (512ull << 20)
                                                                      : (640ull << 20));
        size_t min_reserve_bytes = min_kv_bytes + ws_pad;
        if (opts.vram_reserve_mib >= 0) {
            min_reserve_bytes = std::max(min_reserve_bytes, (size_t)opts.vram_reserve_mib << 20);
        }

        // Plan elastic on-demand GPU Vision headroom so 1st image never OOMs (0 MiB allocated until an image arrives!)
        vit_planned_ = false;
        vit_path_.clear();
        vit_idle_s_ = std::max(0.0, opts.vision_idle_s);
        if (!opts.vision_path.empty() && opts.layer_split.empty() && prop.totalGlobalMem >= (16ull << 30)) {
            ink2::VisionShardInfo vinfo;
            std::string verr0;
            if (ink2::vision_probe(opts.vision_path, vinfo, verr0)) {
                vit_planned_ = true;
                vit_path_ = opts.vision_path;
                const size_t room = strata::ink::InkVisionCuda::weight_bytes_of(vinfo)
                                  + strata::ink::InkVisionCuda::activation_bytes(
                                        vinfo.c, 1024, strata::ink::InkVisionCuda::default_precision(sm_cc))
                                  + (64ull << 20);
                min_reserve_bytes += room;
                std::fprintf(stderr, "[InkCUDA] GPU vision planned: %.0f MiB headroom reserved (elastic_idle_s=%.0f)\n",
                             (double)room / 1048576.0, vit_idle_s_);
            } else {
                std::fprintf(stderr, "[InkCUDA] GPU vision probe failed: %s\n", verr0.c_str());
            }
        }

        // Load .strata v1.1 / .gguf (Unsloth + ggml-org) / HF safetensors trunk + experts (Single-GPU, EP2, Layer-Split, or 4-tier GPU+RAM+SSD!)
        const bool build_screen = opts.enable_dspark && mf.m.dspark.present;
        if (!model_.load_from_model_file(mf, gpu_id_, peer_gpu_id, (float)opts.ep_split, build_screen, err,
                                         min_reserve_bytes, gguf_detail::gguf_dequant_row_f32, gguf_detail::gguf_row_bytes,
                                         opts.vram_experts_gb, opts.ram_experts_gb, opts.ssd_experts,
                                         all_gpus, opts.layer_split, opts.threads)) {
            return false;
        }
        has_q8_planar_ = false;
        has_q4k_planar_ = false;
        has_q5_planar_ = false;
        for (int il = 0; il < model_.man.c.n_phys; ++il) {
            if (model_.moe_info[il].has_q8_gu)      has_q8_planar_  = true;
            if (model_.moe_info[il].has_q4k_planar) has_q4k_planar_ = true;
            if (model_.moe_info[il].has_q5_planar)  has_q5_planar_  = true;
        }
        dspark_cal_ = 1.0f;

        {
            char buf[512];
            if (model_.ls_active) {
                std::string s = "LayerSplit[";
                for (int i = 0; i < model_.n_stages; ++i) {
                    cudaDeviceProp sp{};
                    cudaGetDeviceProperties(&sp, model_.stage_gpu[i]);
                    if (i > 0) s += " + ";
                    char part[128];
                    std::snprintf(part, sizeof(part), "GPU%d:%.48s(%.0fG,L%d-%d)",
                                  model_.stage_gpu[i], sp.name, (double)sp.totalGlobalMem / 1073741824.0,
                                  model_.stage_l0[i], model_.stage_l1[i] - 1);
                    s += part;
                }
                s += "]";
                dev_info_ = s;
            } else if (peer_gpu_id >= 0 && model_.ep2_active) {
                cudaDeviceProp prop1{};
                cudaGetDeviceProperties(&prop1, peer_gpu_id);
                std::snprintf(buf, sizeof(buf), "GPU%d:%.120s + GPU%d:%.120s (sm_%d%d, %.1f+%.1f GiB VRAM, ep2=1)",
                              gpu_id_, prop.name, peer_gpu_id, prop1.name, prop.major, prop.minor,
                              (double)prop.totalGlobalMem / 1073741824.0, (double)prop1.totalGlobalMem / 1073741824.0);
                dev_info_ = buf;
            } else {
                std::snprintf(buf, sizeof(buf), "%.200s (sm_%d%d, %d SMs, %.1f GiB VRAM, sm120_tc=%d)",
                              prop.name, prop.major, prop.minor, prop.multiProcessorCount,
                              (double)prop.totalGlobalMem / 1073741824.0, (int)strata::ink::sm120::available());
                dev_info_ = buf;
            }
        }

        runner_ = std::make_unique<strata::ink::InkCudaRunner>(model_);
        const bool vf_graph_ok = strata::core::allow_1024_thread_cuda_graphs(
            prop.major, prop.minor, strata::core::volta_forever_active());
        runner_->use_cuda_graph = vf_graph_ok && !model_.ep2_active && !model_.ls_active;
        if (const char* pe = std::getenv("STRATA_INK_PROF"); pe && pe[0] == '1') {
            runner_->prof_enabled = true;
            runner_->use_cuda_graph = false;
            INK_CK(cudaEventCreate(&runner_->ev_p0));
            INK_CK(cudaEventCreate(&runner_->ev_p1));
            prof_mode_ = true;
        }
        if (!vf_graph_ok) {
            std::fprintf(stderr, "[inkling-cuda] sm_70 under volta-forever: disabling 1024-thread CUDA Graph capture by default\n");
        }
        runner_->init(max_slots_, std::max(256, opts.max_ctx), std::max(64, opts.chunk), cuda_kvd, kv_offload_mode);
        eff_max_ctx_ = runner_->max_ctx;

        if (opts.enable_dspark && model_.man.has_dspark && !model_.ls_active) {
            dspark_ = std::make_unique<strata::ink::InkDSpark>(*runner_);
            dspark_->init(eff_max_ctx_, 512);
        }

        // Allocate snapshot buffer (3.83 MB) + selected hidden gather buffers
        if (!model_.ls_active) {
            d_sconv_snap_ = strata::ink::dalloc<float>((size_t)strata::ink::kInkVisits * 3 * strata::ink::kInkSconvCh);
        }
        d_h_sel_      = strata::ink::dalloc<float>((size_t)runner_->max_batch * strata::ink::kInkHidden);
        d_sel_idx_    = strata::ink::dalloc<int32_t>(runner_->max_batch);
        slot_alloc_.assign(max_slots_, false);
        snap_active_.assign(max_slots_, false);
        snap_p0_.assign(max_slots_, 0);
        snap_M_.assign(max_slots_, 0);
        dspark_valid_.assign(max_slots_, false);
        prompt_ckpts_.assign(max_slots_, PromptCkpt{});
        park_cache_.clear();
        park_bytes_total_ = 0;
        park_lru_tick_ = 0;
        tree_snap_slot_ = -1;
        initialized_ = true;
        return true;
    }

    bool alloc_slot(int slot, int /*max_ctx*/, KvDtype /*kv_dtype*/, std::string& err) override {
        if (!initialized_ || slot < 0 || slot >= max_slots_) {
            err = "invalid slot " + std::to_string(slot);
            return false;
        }
        slot_alloc_[slot] = true;
        reset_slot(slot);
        return true;
    }

    void free_slot(int slot) override {
        if (slot >= 0 && slot < max_slots_) {
            slot_alloc_[slot] = false;
            snap_active_[slot] = false;
            if (slot < (int)dspark_valid_.size()) dspark_valid_[slot] = false;
            if (slot < (int)prompt_ckpts_.size()) prompt_ckpts_[slot] = PromptCkpt{};
            if (slot == tree_snap_slot_) { tree_snap_ready_ = false; tree_snap_slot_ = -1; }
        }
    }

    void reset_slot(int slot) override {
        if (!initialized_ || slot < 0 || slot >= max_slots_) return;
        runner_->reset_slot(slot);
        snap_active_[slot] = false;
        if (slot < (int)dspark_valid_.size()) dspark_valid_[slot] = false;
        if (slot < (int)prompt_ckpts_.size()) prompt_ckpts_[slot].valid = false;
        if (slot == tree_snap_slot_) { tree_snap_ready_ = false; tree_snap_slot_ = -1; }
    }

    // #6627: Save/restore slot's ShortConv (3.83 MB) + 40 SWA KV ring windows (<=160 MiB in host RAM) + DSpark SWA KV
    // so multi-turn chats and exact repeats reuse the full prior prompt even if hidden thinking or trailing tokens diverged!
    bool save_prompt_checkpoint(int slot, int seq_len) override {
        if (!initialized_ || slot < 0 || slot >= max_slots_ || model_.ls_active || !d_sconv_snap_) return false;
        if (seq_len <= 0 || max_slots_ > 8) return false;
        auto& ck = prompt_ckpts_[slot];
        ck.valid = false;
        ck.seq_len = seq_len;
        // 1. Copy 48-visit ShortConv state via d_sconv_snap_ -> host RAM (3.83 MB)
        const size_t sc_elems = (size_t)strata::ink::kInkVisits * 3 * strata::ink::kInkSconvCh;
        ck.sconv.resize(sc_elems);
        strata::ink::k_ink_sconv_slot_copy<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
            runner_->d_sconv_pool_arr, d_sconv_snap_, slot, runner_->max_slots, true);
        INK_CK(cudaMemcpyAsync(ck.sconv.data(), d_sconv_snap_, sc_elems * sizeof(float), cudaMemcpyDeviceToHost, runner_->st));
        // 2. Copy active SWA KV ring window [start_pos .. seq_len-1] for all 40 SWA visits
        const int start_pos = std::max(0, seq_len - strata::ink::kInkSwaWin);
        const int n_pos = seq_len - start_pos;
        ck.swa_start = start_pos;
        ck.swa_len = n_pos;
        ck.swa_k.clear(); ck.swa_v.clear(); ck.swa_ksc.clear(); ck.swa_vsc.clear();
        for (int v = 0; v < strata::ink::kInkVisits; ++v) {
            const auto& kv = runner_->kv_desc[v];
            if (!kv.is_swa) continue;
            const int cap = kv.cap_pos;
            const int p0 = start_pos % cap;
            const int seg1 = std::min(n_pos, cap - p0);
            const int seg2 = n_pos - seg1;
            const size_t slot_base = (size_t)slot * cap;
            auto copy_d2h = [&](const void* base, size_t elem_b, size_t stride_elems, std::vector<uint8_t>& dst) {
                const size_t off = dst.size();
                dst.resize(off + (size_t)n_pos * stride_elems * elem_b);
                const uint8_t* bp = reinterpret_cast<const uint8_t*>(base);
                INK_CK(cudaMemcpyAsync(dst.data() + off, bp + (slot_base + p0) * stride_elems * elem_b,
                                       (size_t)seg1 * stride_elems * elem_b, cudaMemcpyDeviceToHost, runner_->st));
                if (seg2 > 0) {
                    INK_CK(cudaMemcpyAsync(dst.data() + off + (size_t)seg1 * stride_elems * elem_b,
                                           bp + slot_base * stride_elems * elem_b,
                                           (size_t)seg2 * stride_elems * elem_b, cudaMemcpyDeviceToHost, runner_->st));
                }
            };
            if (kv.kv_fmt == 0) {
                copy_d2h(kv.k_f16, sizeof(__half), strata::ink::kInkKVDim, ck.swa_k);
                copy_d2h(kv.v_f16, sizeof(__half), strata::ink::kInkKVDim, ck.swa_v);
            } else {
                const size_t v_stride = (kv.kv_fmt == 3) ? (strata::ink::kInkKVDim / 2) : strata::ink::kInkKVDim;
                copy_d2h(kv.k_f8, 1, strata::ink::kInkKVDim, ck.swa_k);
                copy_d2h(kv.v_f8, 1, v_stride, ck.swa_v);
                copy_d2h(kv.k_sc, sizeof(float), strata::ink::kInkKVHeads, ck.swa_ksc);
                copy_d2h(kv.v_sc, sizeof(float), strata::ink::kInkKVHeads, ck.swa_vsc);
            }
        }
        // 3. Save DSpark SWA-1025 context KV (layers 0 & 2) + f_rnn row at seq_len-1 for ANY slot 0..n_slots-1!
        ck.has_dspark = false;
        if (dspark_ && dspark_->ready && slot >= 0 && slot < dspark_->n_slots && dspark_valid_[slot] && dspark_->select_slot(slot)) {
            ck.dspark_k.clear(); ck.dspark_v.clear();
            for (int il = 0; il < 3; ++il) {
                if (model_.man.c.dspark_is_swa[il] == 0) continue;
                const int cap = dspark_->ctx_cap[il];
                const int s0 = std::max(0, seq_len - model_.man.c.dspark_swa_win);
                const int np = seq_len - s0;
                const int p0 = s0 % cap;
                const int seg1 = std::min(np, cap - p0);
                const int seg2 = np - seg1;
                auto copy_ds = [&](const __half* src, std::vector<uint8_t>& dst) {
                    const size_t row_b = (size_t)strata::ink::kInkKVDim * sizeof(__half);
                    const size_t off = dst.size();
                    dst.resize(off + (size_t)np * row_b);
                    const uint8_t* bp = reinterpret_cast<const uint8_t*>(src);
                    INK_CK(cudaMemcpyAsync(dst.data() + off, bp + (size_t)p0 * row_b, (size_t)seg1 * row_b, cudaMemcpyDeviceToHost, runner_->st));
                    if (seg2 > 0) {
                        INK_CK(cudaMemcpyAsync(dst.data() + off + (size_t)seg1 * row_b, bp, (size_t)seg2 * row_b, cudaMemcpyDeviceToHost, runner_->st));
                    }
                };
                copy_ds(dspark_->d_ctx_k[il], ck.dspark_k);
                copy_ds(dspark_->d_ctx_v[il], ck.dspark_v);
            }
            ck.dspark_frnn.resize(strata::ink::kInkHidden);
            const int fr_slot = (seq_len - 1) % dspark_->frnn_cap;
            INK_CK(cudaMemcpyAsync(ck.dspark_frnn.data(), dspark_->d_f_rnn + (size_t)fr_slot * strata::ink::kInkHidden,
                                   (size_t)strata::ink::kInkHidden * sizeof(float), cudaMemcpyDeviceToHost, runner_->st));
            ck.has_dspark = true;
        }
        INK_CK(cudaStreamSynchronize(runner_->st));
        ck.valid = true;
        return true;
    }

    bool restore_prompt_checkpoint(int slot, int seq_len) override {
        if (!initialized_ || slot < 0 || slot >= max_slots_ || model_.ls_active || !d_sconv_snap_) return false;
        if (slot >= (int)prompt_ckpts_.size()) return false;
        const auto& ck = prompt_ckpts_[slot];
        if (!ck.valid || ck.seq_len != seq_len) return false;
        snap_active_[slot] = false;
        if (slot == tree_snap_slot_) { tree_snap_ready_ = false; tree_snap_slot_ = -1; }
        // 1. Restore ShortConv state
        const size_t sc_elems = (size_t)strata::ink::kInkVisits * 3 * strata::ink::kInkSconvCh;
        INK_CK(cudaMemcpyAsync(d_sconv_snap_, ck.sconv.data(), sc_elems * sizeof(float), cudaMemcpyHostToDevice, runner_->st));
        strata::ink::k_ink_sconv_slot_copy<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
            runner_->d_sconv_pool_arr, d_sconv_snap_, slot, runner_->max_slots, false);
        // 2. Restore 40 SWA KV ring windows (Global KV is append-only and already intact at [0..seq_len-1]!)
        size_t ok = 0, ov = 0, oks = 0, ovs = 0;
        const int start_pos = ck.swa_start;
        const int n_pos = ck.swa_len;
        for (int v = 0; v < strata::ink::kInkVisits; ++v) {
            const auto& kv = runner_->kv_desc[v];
            if (!kv.is_swa) continue;
            const int cap = kv.cap_pos;
            const int p0 = start_pos % cap;
            const int seg1 = std::min(n_pos, cap - p0);
            const int seg2 = n_pos - seg1;
            const size_t slot_base = (size_t)slot * cap;
            auto copy_h2d = [&](void* base, size_t elem_b, size_t stride_elems, const std::vector<uint8_t>& src, size_t& off) {
                uint8_t* bp = reinterpret_cast<uint8_t*>(base);
                INK_CK(cudaMemcpyAsync(bp + (slot_base + p0) * stride_elems * elem_b, src.data() + off,
                                       (size_t)seg1 * stride_elems * elem_b, cudaMemcpyHostToDevice, runner_->st));
                if (seg2 > 0) {
                    INK_CK(cudaMemcpyAsync(bp + slot_base * stride_elems * elem_b,
                                           src.data() + off + (size_t)seg1 * stride_elems * elem_b,
                                           (size_t)seg2 * stride_elems * elem_b, cudaMemcpyHostToDevice, runner_->st));
                }
                off += (size_t)n_pos * stride_elems * elem_b;
            };
            if (kv.kv_fmt == 0) {
                copy_h2d(kv.k_f16, sizeof(__half), strata::ink::kInkKVDim, ck.swa_k, ok);
                copy_h2d(kv.v_f16, sizeof(__half), strata::ink::kInkKVDim, ck.swa_v, ov);
            } else {
                const size_t v_stride = (kv.kv_fmt == 3) ? (strata::ink::kInkKVDim / 2) : strata::ink::kInkKVDim;
                copy_h2d(kv.k_f8, 1, strata::ink::kInkKVDim, ck.swa_k, ok);
                copy_h2d(kv.v_f8, 1, v_stride, ck.swa_v, ov);
                copy_h2d(kv.k_sc, sizeof(float), strata::ink::kInkKVHeads, ck.swa_ksc, oks);
                copy_h2d(kv.v_sc, sizeof(float), strata::ink::kInkKVHeads, ck.swa_vsc, ovs);
            }
        }
        // 3. Restore DSpark SWA-1025 context KV + f_rnn row for ANY slot 0..n_slots-1!
        if (ck.has_dspark && dspark_ && dspark_->ready && slot >= 0 && slot < dspark_->n_slots && dspark_->select_slot(slot)) {
            size_t dk_o = 0, dv_o = 0;
            for (int il = 0; il < 3; ++il) {
                if (model_.man.c.dspark_is_swa[il] == 0) continue;
                const int cap = dspark_->ctx_cap[il];
                const int s0 = std::max(0, seq_len - model_.man.c.dspark_swa_win);
                const int np = seq_len - s0;
                const int p0 = s0 % cap;
                const int seg1 = std::min(np, cap - p0);
                const int seg2 = np - seg1;
                auto copy_ds_h2d = [&](__half* dst, const std::vector<uint8_t>& src, size_t& off) {
                    const size_t row_b = (size_t)strata::ink::kInkKVDim * sizeof(__half);
                    uint8_t* bp = reinterpret_cast<uint8_t*>(dst);
                    INK_CK(cudaMemcpyAsync(bp + (size_t)p0 * row_b, src.data() + off, (size_t)seg1 * row_b, cudaMemcpyHostToDevice, runner_->st));
                    if (seg2 > 0) {
                        INK_CK(cudaMemcpyAsync(bp, src.data() + off + (size_t)seg1 * row_b, (size_t)seg2 * row_b, cudaMemcpyHostToDevice, runner_->st));
                    }
                    off += (size_t)np * row_b;
                };
                copy_ds_h2d(dspark_->d_ctx_k[il], ck.dspark_k, dk_o);
                copy_ds_h2d(dspark_->d_ctx_v[il], ck.dspark_v, dv_o);
            }
            const int fr_slot = (seq_len - 1) % dspark_->frnn_cap;
            INK_CK(cudaMemcpyAsync(dspark_->d_f_rnn + (size_t)fr_slot * strata::ink::kInkHidden, ck.dspark_frnn.data(),
                                   (size_t)strata::ink::kInkHidden * sizeof(float), cudaMemcpyHostToDevice, runner_->st));
            dspark_valid_[slot] = true;
        }
        INK_CK(cudaStreamSynchronize(runner_->st));
        return true;
    }

    // Direct GPU-to-GPU idle slot migration (~1.5 ms on 1008 GB/s GDDR6X!) for GEN <-> BGEN slot switching!
    bool copy_slot_state(int src_slot, int dst_slot, int seq_len, bool from_prompt_ckpt = false) override {
        if (!initialized_ || model_.ls_active || !d_sconv_snap_ || seq_len <= 0) return false;
        if (src_slot < 0 || src_slot >= max_slots_ || dst_slot < 0 || dst_slot >= max_slots_ || src_slot == dst_slot) return false;
        if (from_prompt_ckpt) {
            if (src_slot >= (int)prompt_ckpts_.size() || !prompt_ckpts_[src_slot].valid || prompt_ckpts_[src_slot].seq_len != seq_len) return false;
        }
        if (!runner_->ensure_global_kv_cap(seq_len)) return false;
        snap_active_[dst_slot] = false;
        if (dst_slot == tree_snap_slot_) { tree_snap_ready_ = false; tree_snap_slot_ = -1; }
        prompt_ckpts_[dst_slot].valid = false;

        // 1. Copy 8 Global KV visits [0..seq_len-1] src_slot -> dst_slot
        for (int v = 0; v < strata::ink::kInkVisits; ++v) {
            const auto& kv = runner_->kv_desc[v];
            if (kv.is_swa) continue;
            auto copy_glob_d2d = [&](void* dev_base, void* host_base, size_t elem_b, size_t stride_elems) {
                const int d_n = std::min(seq_len, kv.dev_cap);
                const int h_n = std::max(0, seq_len - kv.dev_cap);
                const size_t row_b = stride_elems * elem_b;
                if (d_n > 0 && dev_base) {
                    uint8_t* bp = reinterpret_cast<uint8_t*>(dev_base);
                    const int d_stride = (kv.host_cap > 0) ? kv.dev_cap : kv.cap_pos;
                    INK_CK(cudaMemcpyAsync(bp + (size_t)dst_slot * d_stride * row_b,
                                           bp + (size_t)src_slot * d_stride * row_b,
                                           (size_t)d_n * row_b, cudaMemcpyDeviceToDevice, runner_->st));
                }
                if (h_n > 0 && host_base) {
                    uint8_t* bp = reinterpret_cast<uint8_t*>(host_base);
                    INK_CK(cudaMemcpyAsync(bp + (size_t)dst_slot * kv.host_cap * row_b,
                                           bp + (size_t)src_slot * kv.host_cap * row_b,
                                           (size_t)h_n * row_b, cudaMemcpyHostToHost, runner_->st));
                }
            };
            if (kv.kv_fmt == 0) {
                copy_glob_d2d(kv.k_f16, kv.h_k_f16, sizeof(__half), strata::ink::kInkKVDim);
                copy_glob_d2d(kv.v_f16, kv.h_v_f16, sizeof(__half), strata::ink::kInkKVDim);
            } else {
                const size_t v_stride = (kv.kv_fmt == 3) ? (strata::ink::kInkKVDim / 2) : strata::ink::kInkKVDim;
                copy_glob_d2d(kv.k_f8, kv.h_k_f8, 1, strata::ink::kInkKVDim);
                copy_glob_d2d(kv.v_f8, kv.h_v_f8, 1, v_stride);
                copy_glob_d2d(kv.k_sc, kv.h_k_sc, sizeof(float), strata::ink::kInkKVHeads);
                copy_glob_d2d(kv.v_sc, kv.h_v_sc, sizeof(float), strata::ink::kInkKVHeads);
            }
        }
        // 2. Copy DSpark Global KV (layer 1) if both slots have DSpark
        const bool ds_copy_ok = dspark_ && dspark_->ready &&
                                src_slot < dspark_->n_slots && dst_slot < dspark_->n_slots &&
                                dspark_valid_[src_slot];
        dspark_valid_[dst_slot] = false;
        if (ds_copy_ok) {
            dspark_->save_active_slot();
            if (dspark_->select_slot(dst_slot) && dspark_->ensure_ctx_cap(seq_len)) {
                dspark_->save_active_slot();
                const auto& sc_src = dspark_->slot_ctxs[src_slot];
                const auto& sc_dst = dspark_->slot_ctxs[dst_slot];
                const size_t row_b = (size_t)strata::ink::kInkKVDim * sizeof(__half);
                for (int il = 0; il < 3; ++il) {
                    if (model_.man.c.dspark_is_swa[il] == 0) {
                        const int np = std::min(seq_len, std::min(sc_src.ctx_cap[il], sc_dst.ctx_cap[il]));
                        INK_CK(cudaMemcpyAsync(sc_dst.d_ctx_k[il], sc_src.d_ctx_k[il], (size_t)np * row_b, cudaMemcpyDeviceToDevice, runner_->st));
                        INK_CK(cudaMemcpyAsync(sc_dst.d_ctx_v[il], sc_src.d_ctx_v[il], (size_t)np * row_b, cudaMemcpyDeviceToDevice, runner_->st));
                    } else if (!from_prompt_ckpt) {
                        const int np = std::min(sc_src.ctx_cap[il], sc_dst.ctx_cap[il]);
                        INK_CK(cudaMemcpyAsync(sc_dst.d_ctx_k[il], sc_src.d_ctx_k[il], (size_t)np * row_b, cudaMemcpyDeviceToDevice, runner_->st));
                        INK_CK(cudaMemcpyAsync(sc_dst.d_ctx_v[il], sc_src.d_ctx_v[il], (size_t)np * row_b, cudaMemcpyDeviceToDevice, runner_->st));
                    }
                }
                if (!from_prompt_ckpt) {
                    INK_CK(cudaMemcpyAsync(sc_dst.d_f_rnn, sc_src.d_f_rnn,
                                           (size_t)dspark_->frnn_cap * strata::ink::kInkHidden * sizeof(float),
                                           cudaMemcpyDeviceToDevice, runner_->st));
                }
                dspark_valid_[dst_slot] = true;
            }
        }

        if (from_prompt_ckpt) {
            prompt_ckpts_[dst_slot] = prompt_ckpts_[src_slot];
            return restore_prompt_checkpoint(dst_slot, seq_len);
        }

        // 3. Copy ShortConv + 40 SWA KV visits src_slot -> dst_slot
        strata::ink::k_ink_sconv_slot_copy<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
            runner_->d_sconv_pool_arr, d_sconv_snap_, src_slot, runner_->max_slots, true);
        strata::ink::k_ink_sconv_slot_copy<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
            runner_->d_sconv_pool_arr, d_sconv_snap_, dst_slot, runner_->max_slots, false);
        for (int v = 0; v < strata::ink::kInkVisits; ++v) {
            const auto& kv = runner_->kv_desc[v];
            if (!kv.is_swa) continue;
            const size_t cap = (size_t)kv.cap_pos;
            auto copy_swa_d2d = [&](void* base, size_t elem_b, size_t stride_elems) {
                uint8_t* bp = reinterpret_cast<uint8_t*>(base);
                const size_t bytes = cap * stride_elems * elem_b;
                INK_CK(cudaMemcpyAsync(bp + (size_t)dst_slot * bytes, bp + (size_t)src_slot * bytes,
                                       bytes, cudaMemcpyDeviceToDevice, runner_->st));
            };
            if (kv.kv_fmt == 0) {
                copy_swa_d2d(kv.k_f16, sizeof(__half), strata::ink::kInkKVDim);
                copy_swa_d2d(kv.v_f16, sizeof(__half), strata::ink::kInkKVDim);
            } else {
                const size_t v_stride = (kv.kv_fmt == 3) ? (strata::ink::kInkKVDim / 2) : strata::ink::kInkKVDim;
                copy_swa_d2d(kv.k_f8, 1, strata::ink::kInkKVDim);
                copy_swa_d2d(kv.v_f8, 1, v_stride);
                copy_swa_d2d(kv.k_sc, sizeof(float), strata::ink::kInkKVHeads);
                copy_swa_d2d(kv.v_sc, sizeof(float), strata::ink::kInkKVHeads);
            }
        }
        if (prompt_ckpts_[src_slot].valid) prompt_ckpts_[dst_slot] = prompt_ckpts_[src_slot];
        INK_CK(cudaStreamSynchronize(runner_->st));
        return true;
    }

    // Host RAM Multi-Conversation Park Cache (up to 16 conversations / 16 GiB RAM!)
    // Preserves BOTH full_prefix AND turn-boundary prompt_ckpt so >=4 concurrent chats on 3 slots NEVER lose KV!
    bool park_slot_state(
        int slot,
        const std::vector<int32_t>& full_prefix,
        const std::vector<int32_t>& ckpt_prefix) override {
        if (!initialized_ || model_.ls_active || !d_sconv_snap_ || slot < 0 || slot >= max_slots_) return false;
        const int seq_len = static_cast<int>(full_prefix.size());
        if (seq_len < 512) return false;

        // Deduplicate: replace existing parked conversation if same chat (matches >= 512 leading tokens and grows/equals it)
        int replace_idx = -1;
        for (int i = 0; i < (int)park_cache_.size(); ++i) {
            const auto& e = park_cache_[i];
            if (e.full_prefix == full_prefix) {
                park_cache_[i].lru_tick = ++park_lru_tick_;
                return true;
            }
            const size_t cmp_n = std::min<size_t>(std::min(e.full_prefix.size(), full_prefix.size()), 512);
            if (cmp_n >= 512 && std::memcmp(e.full_prefix.data(), full_prefix.data(), cmp_n * sizeof(int32_t)) == 0) {
                // Check if old full or ckpt is a prefix of new full_prefix
                const size_t old_n = e.full_prefix.size();
                if (old_n <= full_prefix.size() &&
                    std::memcmp(e.full_prefix.data(), full_prefix.data(), old_n * sizeof(int32_t)) == 0) {
                    replace_idx = i;
                    break;
                }
                if (e.has_ckpt && e.ckpt_prefix.size() <= full_prefix.size() &&
                    std::memcmp(e.ckpt_prefix.data(), full_prefix.data(), e.ckpt_prefix.size() * sizeof(int32_t)) == 0) {
                    replace_idx = i;
                    break;
                }
            }
        }

        ParkedConv pc;
        pc.full_prefix = full_prefix;
        pc.seq_len = seq_len;
        pc.lru_tick = ++park_lru_tick_;
        pc.kv_fmt = (uint8_t)runner_->kv_dtype;

        // 1. Capture ShortConv (3.83 MB)
        const size_t sc_elems = (size_t)strata::ink::kInkVisits * 3 * strata::ink::kInkSconvCh;
        pc.sconv.resize(sc_elems);
        strata::ink::k_ink_sconv_slot_copy<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
            runner_->d_sconv_pool_arr, d_sconv_snap_, slot, runner_->max_slots, true);
        INK_CK(cudaMemcpyAsync(pc.sconv.data(), d_sconv_snap_, sc_elems * sizeof(float), cudaMemcpyDeviceToHost, runner_->st));

        // 2. Capture 40 SWA KV ring windows [swa_start .. seq_len-1]
        const int start_pos = std::max(0, seq_len - strata::ink::kInkSwaWin);
        const int n_pos = seq_len - start_pos;
        pc.swa_start = start_pos;
        pc.swa_len = n_pos;
        for (int v = 0; v < strata::ink::kInkVisits; ++v) {
            const auto& kv = runner_->kv_desc[v];
            if (!kv.is_swa) continue;
            const int cap = kv.cap_pos;
            const int p0 = start_pos % cap;
            const int seg1 = std::min(n_pos, cap - p0);
            const int seg2 = n_pos - seg1;
            const size_t slot_base = (size_t)slot * cap;
            auto copy_d2h = [&](const void* base, size_t elem_b, size_t stride_elems, std::vector<uint8_t>& dst) {
                const size_t off = dst.size();
                dst.resize(off + (size_t)n_pos * stride_elems * elem_b);
                const uint8_t* bp = reinterpret_cast<const uint8_t*>(base);
                INK_CK(cudaMemcpyAsync(dst.data() + off, bp + (slot_base + p0) * stride_elems * elem_b,
                                       (size_t)seg1 * stride_elems * elem_b, cudaMemcpyDeviceToHost, runner_->st));
                if (seg2 > 0) {
                    INK_CK(cudaMemcpyAsync(dst.data() + off + (size_t)seg1 * stride_elems * elem_b,
                                           bp + slot_base * stride_elems * elem_b,
                                           (size_t)seg2 * stride_elems * elem_b, cudaMemcpyDeviceToHost, runner_->st));
                }
            };
            if (kv.kv_fmt == 0) {
                copy_d2h(kv.k_f16, sizeof(__half), strata::ink::kInkKVDim, pc.swa_k);
                copy_d2h(kv.v_f16, sizeof(__half), strata::ink::kInkKVDim, pc.swa_v);
            } else {
                const size_t v_stride = (kv.kv_fmt == 3) ? (strata::ink::kInkKVDim / 2) : strata::ink::kInkKVDim;
                copy_d2h(kv.k_f8, 1, strata::ink::kInkKVDim, pc.swa_k);
                copy_d2h(kv.v_f8, 1, v_stride, pc.swa_v);
                copy_d2h(kv.k_sc, sizeof(float), strata::ink::kInkKVHeads, pc.swa_ksc);
                copy_d2h(kv.v_sc, sizeof(float), strata::ink::kInkKVHeads, pc.swa_vsc);
            }
        }

        // 3. Capture 8 Global KV visits [0..seq_len-1]
        for (int v = 0; v < strata::ink::kInkVisits; ++v) {
            const auto& kv = runner_->kv_desc[v];
            if (kv.is_swa) continue;
            auto copy_glob_d2h = [&](const void* dev_base, const void* host_base, size_t elem_b, size_t stride_elems, std::vector<uint8_t>& dst) {
                const size_t row_b = stride_elems * elem_b;
                const size_t off = dst.size();
                dst.resize(off + (size_t)seq_len * row_b);
                const int d_n = std::min(seq_len, kv.dev_cap);
                const int h_n = std::max(0, seq_len - kv.dev_cap);
                if (d_n > 0 && dev_base) {
                    const uint8_t* bp = reinterpret_cast<const uint8_t*>(dev_base);
                    const int d_stride = (kv.host_cap > 0) ? kv.dev_cap : kv.cap_pos;
                    INK_CK(cudaMemcpyAsync(dst.data() + off, bp + (size_t)slot * d_stride * row_b,
                                           (size_t)d_n * row_b, cudaMemcpyDeviceToHost, runner_->st));
                }
                if (h_n > 0 && host_base) {
                    const uint8_t* bp = reinterpret_cast<const uint8_t*>(host_base);
                    std::memcpy(dst.data() + off + (size_t)d_n * row_b, bp + (size_t)slot * kv.host_cap * row_b, (size_t)h_n * row_b);
                }
            };
            if (kv.kv_fmt == 0) {
                copy_glob_d2h(kv.k_f16, kv.h_k_f16, sizeof(__half), strata::ink::kInkKVDim, pc.glob_k);
                copy_glob_d2h(kv.v_f16, kv.h_v_f16, sizeof(__half), strata::ink::kInkKVDim, pc.glob_v);
            } else {
                const size_t v_stride = (kv.kv_fmt == 3) ? (strata::ink::kInkKVDim / 2) : strata::ink::kInkKVDim;
                copy_glob_d2h(kv.k_f8, kv.h_k_f8, 1, strata::ink::kInkKVDim, pc.glob_k);
                copy_glob_d2h(kv.v_f8, kv.h_v_f8, 1, v_stride, pc.glob_v);
                copy_glob_d2h(kv.k_sc, kv.h_k_sc, sizeof(float), strata::ink::kInkKVHeads, pc.glob_ksc);
                copy_glob_d2h(kv.v_sc, kv.h_v_sc, sizeof(float), strata::ink::kInkKVHeads, pc.glob_vsc);
            }
        }

        // 4. Capture DSpark SWA + Global + f_rnn if valid on this slot
        pc.has_dspark = false;
        if (dspark_ && dspark_->ready && slot < dspark_->n_slots && dspark_valid_[slot] && dspark_->select_slot(slot)) {
            const size_t row_b = (size_t)strata::ink::kInkKVDim * sizeof(__half);
            for (int il = 0; il < 3; ++il) {
                if (model_.man.c.dspark_is_swa[il] != 0) {
                    const int cap = dspark_->ctx_cap[il];
                    const int s0 = std::max(0, seq_len - model_.man.c.dspark_swa_win);
                    const int np = seq_len - s0;
                    const int p0 = s0 % cap;
                    const int seg1 = std::min(np, cap - p0);
                    const int seg2 = np - seg1;
                    auto copy_ds = [&](const __half* src, std::vector<uint8_t>& dst) {
                        const size_t off = dst.size();
                        dst.resize(off + (size_t)np * row_b);
                        const uint8_t* bp = reinterpret_cast<const uint8_t*>(src);
                        INK_CK(cudaMemcpyAsync(dst.data() + off, bp + (size_t)p0 * row_b, (size_t)seg1 * row_b, cudaMemcpyDeviceToHost, runner_->st));
                        if (seg2 > 0) INK_CK(cudaMemcpyAsync(dst.data() + off + (size_t)seg1 * row_b, bp, (size_t)seg2 * row_b, cudaMemcpyDeviceToHost, runner_->st));
                    };
                    copy_ds(dspark_->d_ctx_k[il], pc.dspark_swa_k);
                    copy_ds(dspark_->d_ctx_v[il], pc.dspark_swa_v);
                } else {
                    const int np = std::min(seq_len, dspark_->ctx_cap[il]);
                    pc.dspark_glob_len = np;
                    pc.dspark_glob_k.resize((size_t)np * row_b);
                    pc.dspark_glob_v.resize((size_t)np * row_b);
                    INK_CK(cudaMemcpyAsync(pc.dspark_glob_k.data(), dspark_->d_ctx_k[il], (size_t)np * row_b, cudaMemcpyDeviceToHost, runner_->st));
                    INK_CK(cudaMemcpyAsync(pc.dspark_glob_v.data(), dspark_->d_ctx_v[il], (size_t)np * row_b, cudaMemcpyDeviceToHost, runner_->st));
                }
            }
            pc.dspark_frnn.resize(strata::ink::kInkHidden);
            const int fr_slot = (seq_len - 1) % dspark_->frnn_cap;
            INK_CK(cudaMemcpyAsync(pc.dspark_frnn.data(), dspark_->d_f_rnn + (size_t)fr_slot * strata::ink::kInkHidden,
                                   (size_t)strata::ink::kInkHidden * sizeof(float), cudaMemcpyDeviceToHost, runner_->st));
            pc.has_dspark = true;
        }
        INK_CK(cudaStreamSynchronize(runner_->st));

        // 5. Attach the slot's saved turn-boundary PromptCkpt (already in RAM, shares Global KV!)
        if (!ckpt_prefix.empty() && slot < (int)prompt_ckpts_.size() &&
            prompt_ckpts_[slot].valid && prompt_ckpts_[slot].seq_len == (int)ckpt_prefix.size() &&
            prompt_ckpts_[slot].seq_len <= seq_len) {
            pc.has_ckpt = true;
            pc.ckpt_prefix = ckpt_prefix;
            pc.ckpt = prompt_ckpts_[slot];
        }

        pc.approx_bytes = pc.sconv.size() * 4 + pc.swa_k.size() + pc.swa_v.size() + pc.swa_ksc.size() + pc.swa_vsc.size() +
                          pc.glob_k.size() + pc.glob_v.size() + pc.glob_ksc.size() + pc.glob_vsc.size() +
                          pc.dspark_swa_k.size() + pc.dspark_swa_v.size() + pc.dspark_glob_k.size() + pc.dspark_glob_v.size() +
                          (pc.has_ckpt ? (pc.ckpt.sconv.size() * 4 + pc.ckpt.swa_k.size() + pc.ckpt.swa_v.size()) : 0);

        if (replace_idx >= 0) {
            park_bytes_total_ -= park_cache_[replace_idx].approx_bytes;
            park_cache_[replace_idx] = std::move(pc);
            park_bytes_total_ += park_cache_[replace_idx].approx_bytes;
        } else {
            park_bytes_total_ += pc.approx_bytes;
            park_cache_.push_back(std::move(pc));
        }

        // Enforce 16-entry / 16 GiB LRU cap
        constexpr size_t kMaxParkEntries = 16;
        constexpr size_t kMaxParkBytes   = 16ull << 30;
        while (park_cache_.size() > kMaxParkEntries || (park_cache_.size() > 1 && park_bytes_total_ > kMaxParkBytes)) {
            int lru_i = 0;
            for (int i = 1; i < (int)park_cache_.size(); ++i) {
                if (park_cache_[i].lru_tick < park_cache_[lru_i].lru_tick) lru_i = i;
            }
            park_bytes_total_ -= park_cache_[lru_i].approx_bytes;
            park_cache_.erase(park_cache_.begin() + lru_i);
        }
        return true;
    }

    int peek_best_parked(const std::vector<int32_t>& prompt_ids) const override {
        int best = 0;
        const size_t plen = prompt_ids.size();
        for (const auto& pc : park_cache_) {
            if (pc.full_prefix.size() < plen && (int)pc.full_prefix.size() > best &&
                std::memcmp(pc.full_prefix.data(), prompt_ids.data(), pc.full_prefix.size() * sizeof(int32_t)) == 0) {
                best = (int)pc.full_prefix.size();
            }
            if (pc.has_ckpt && pc.ckpt_prefix.size() < plen && (int)pc.ckpt_prefix.size() > best &&
                std::memcmp(pc.ckpt_prefix.data(), prompt_ids.data(), pc.ckpt_prefix.size() * sizeof(int32_t)) == 0) {
                best = (int)pc.ckpt_prefix.size();
            }
        }
        return best;
    }

    int restore_best_parked(
        int dst_slot,
        const std::vector<int32_t>& prompt_ids,
        int min_beat_len,
        std::vector<int32_t>& out_prefix) override {
        if (!initialized_ || model_.ls_active || !d_sconv_snap_ || dst_slot < 0 || dst_slot >= max_slots_) return 0;
        int best_i = -1, best_len = min_beat_len;
        bool best_use_ckpt = false;
        const size_t plen = prompt_ids.size();
        for (int i = 0; i < (int)park_cache_.size(); ++i) {
            const auto& pc = park_cache_[i];
            if (pc.full_prefix.size() < plen && (int)pc.full_prefix.size() > best_len &&
                std::memcmp(pc.full_prefix.data(), prompt_ids.data(), pc.full_prefix.size() * sizeof(int32_t)) == 0) {
                best_i = i; best_len = (int)pc.full_prefix.size(); best_use_ckpt = false;
            }
            if (pc.has_ckpt && pc.ckpt_prefix.size() < plen && (int)pc.ckpt_prefix.size() > best_len &&
                std::memcmp(pc.ckpt_prefix.data(), prompt_ids.data(), pc.ckpt_prefix.size() * sizeof(int32_t)) == 0) {
                best_i = i; best_len = (int)pc.ckpt_prefix.size(); best_use_ckpt = true;
            }
        }
        if (best_i < 0) return 0;
        auto& pc = park_cache_[best_i];
        if (pc.kv_fmt != (uint8_t)runner_->kv_dtype) return 0;
        if (!runner_->ensure_global_kv_cap(best_len)) return 0;

        pc.lru_tick = ++park_lru_tick_;
        snap_active_[dst_slot] = false;
        if (dst_slot == tree_snap_slot_) { tree_snap_ready_ = false; tree_snap_slot_ = -1; }
        prompt_ckpts_[dst_slot].valid = false;

        // 1. Restore 8 Global KV visits [0..best_len-1]
        size_t gk_o = 0, gv_o = 0, gks_o = 0, gvs_o = 0;
        for (int v = 0; v < strata::ink::kInkVisits; ++v) {
            const auto& kv = runner_->kv_desc[v];
            if (kv.is_swa) continue;
            auto copy_glob_h2d = [&](void* dev_base, void* host_base, size_t elem_b, size_t stride_elems,
                                     const std::vector<uint8_t>& src, size_t& off) {
                const size_t row_b = stride_elems * elem_b;
                const int d_n = std::min(best_len, kv.dev_cap);
                const int h_n = std::max(0, best_len - kv.dev_cap);
                if (d_n > 0 && dev_base) {
                    uint8_t* bp = reinterpret_cast<uint8_t*>(dev_base);
                    const int d_stride = (kv.host_cap > 0) ? kv.dev_cap : kv.cap_pos;
                    INK_CK(cudaMemcpyAsync(bp + (size_t)dst_slot * d_stride * row_b, src.data() + off,
                                           (size_t)d_n * row_b, cudaMemcpyHostToDevice, runner_->st));
                }
                if (h_n > 0 && host_base) {
                    uint8_t* bp = reinterpret_cast<uint8_t*>(host_base);
                    std::memcpy(bp + (size_t)dst_slot * kv.host_cap * row_b, src.data() + off + (size_t)d_n * row_b, (size_t)h_n * row_b);
                }
                off += (size_t)pc.seq_len * row_b;
            };
            if (kv.kv_fmt == 0) {
                copy_glob_h2d(kv.k_f16, kv.h_k_f16, sizeof(__half), strata::ink::kInkKVDim, pc.glob_k, gk_o);
                copy_glob_h2d(kv.v_f16, kv.h_v_f16, sizeof(__half), strata::ink::kInkKVDim, pc.glob_v, gv_o);
            } else {
                const size_t v_stride = (kv.kv_fmt == 3) ? (strata::ink::kInkKVDim / 2) : strata::ink::kInkKVDim;
                copy_glob_h2d(kv.k_f8, kv.h_k_f8, 1, strata::ink::kInkKVDim, pc.glob_k, gk_o);
                copy_glob_h2d(kv.v_f8, kv.h_v_f8, 1, v_stride, pc.glob_v, gv_o);
                copy_glob_h2d(kv.k_sc, kv.h_k_sc, sizeof(float), strata::ink::kInkKVHeads, pc.glob_ksc, gks_o);
                copy_glob_h2d(kv.v_sc, kv.h_v_sc, sizeof(float), strata::ink::kInkKVHeads, pc.glob_vsc, gvs_o);
            }
        }

        // 2. Restore DSpark Global KV (layer 1) if valid
        dspark_valid_[dst_slot] = false;
        if (pc.has_dspark && pc.dspark_glob_len >= best_len &&
            dspark_ && dspark_->ready && dst_slot < dspark_->n_slots &&
            dspark_->select_slot(dst_slot) && dspark_->ensure_ctx_cap(best_len)) {
            const size_t row_b = (size_t)strata::ink::kInkKVDim * sizeof(__half);
            for (int il = 0; il < 3; ++il) {
                if (model_.man.c.dspark_is_swa[il] == 0) {
                    INK_CK(cudaMemcpyAsync(dspark_->d_ctx_k[il], pc.dspark_glob_k.data(), (size_t)best_len * row_b, cudaMemcpyHostToDevice, runner_->st));
                    INK_CK(cudaMemcpyAsync(dspark_->d_ctx_v[il], pc.dspark_glob_v.data(), (size_t)best_len * row_b, cudaMemcpyHostToDevice, runner_->st));
                }
            }
            if (!best_use_ckpt) {
                size_t dsk_o = 0, dsv_o = 0;
                for (int il = 0; il < 3; ++il) {
                    if (model_.man.c.dspark_is_swa[il] == 0) continue;
                    const int cap = dspark_->ctx_cap[il];
                    const int s0 = std::max(0, best_len - model_.man.c.dspark_swa_win);
                    const int np = best_len - s0;
                    const int p0 = s0 % cap;
                    const int seg1 = std::min(np, cap - p0);
                    const int seg2 = np - seg1;
                    auto copy_ds_h2d = [&](__half* dst, const std::vector<uint8_t>& src, size_t& off) {
                        uint8_t* bp = reinterpret_cast<uint8_t*>(dst);
                        INK_CK(cudaMemcpyAsync(bp + (size_t)p0 * row_b, src.data() + off, (size_t)seg1 * row_b, cudaMemcpyHostToDevice, runner_->st));
                        if (seg2 > 0) INK_CK(cudaMemcpyAsync(bp, src.data() + off + (size_t)seg1 * row_b, (size_t)seg2 * row_b, cudaMemcpyHostToDevice, runner_->st));
                        off += (size_t)np * row_b;
                    };
                    copy_ds_h2d(dspark_->d_ctx_k[il], pc.dspark_swa_k, dsk_o);
                    copy_ds_h2d(dspark_->d_ctx_v[il], pc.dspark_swa_v, dsv_o);
                }
                const int fr_slot = (best_len - 1) % dspark_->frnn_cap;
                INK_CK(cudaMemcpyAsync(dspark_->d_f_rnn + (size_t)fr_slot * strata::ink::kInkHidden, pc.dspark_frnn.data(),
                                       (size_t)strata::ink::kInkHidden * sizeof(float), cudaMemcpyHostToDevice, runner_->st));
                dspark_valid_[dst_slot] = true;
            }
        }

        if (best_use_ckpt) {
            prompt_ckpts_[dst_slot] = pc.ckpt;
            if (!restore_prompt_checkpoint(dst_slot, best_len)) return 0;
            out_prefix = pc.ckpt_prefix;
            return best_len;
        }

        // 3. Restore ShortConv + 40 SWA windows from full parked state
        const size_t sc_elems = (size_t)strata::ink::kInkVisits * 3 * strata::ink::kInkSconvCh;
        INK_CK(cudaMemcpyAsync(d_sconv_snap_, pc.sconv.data(), sc_elems * sizeof(float), cudaMemcpyHostToDevice, runner_->st));
        strata::ink::k_ink_sconv_slot_copy<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
            runner_->d_sconv_pool_arr, d_sconv_snap_, dst_slot, runner_->max_slots, false);
        size_t ok = 0, ov = 0, oks = 0, ovs = 0;
        const int start_pos = pc.swa_start;
        const int n_pos = pc.swa_len;
        for (int v = 0; v < strata::ink::kInkVisits; ++v) {
            const auto& kv = runner_->kv_desc[v];
            if (!kv.is_swa) continue;
            const int cap = kv.cap_pos;
            const int p0 = start_pos % cap;
            const int seg1 = std::min(n_pos, cap - p0);
            const int seg2 = n_pos - seg1;
            const size_t slot_base = (size_t)dst_slot * cap;
            auto copy_h2d = [&](void* base, size_t elem_b, size_t stride_elems, const std::vector<uint8_t>& src, size_t& off) {
                uint8_t* bp = reinterpret_cast<uint8_t*>(base);
                INK_CK(cudaMemcpyAsync(bp + (slot_base + p0) * stride_elems * elem_b, src.data() + off,
                                       (size_t)seg1 * stride_elems * elem_b, cudaMemcpyHostToDevice, runner_->st));
                if (seg2 > 0) {
                    INK_CK(cudaMemcpyAsync(bp + slot_base * stride_elems * elem_b,
                                           src.data() + off + (size_t)seg1 * stride_elems * elem_b,
                                           (size_t)seg2 * stride_elems * elem_b, cudaMemcpyHostToDevice, runner_->st));
                }
                off += (size_t)n_pos * stride_elems * elem_b;
            };
            if (kv.kv_fmt == 0) {
                copy_h2d(kv.k_f16, sizeof(__half), strata::ink::kInkKVDim, pc.swa_k, ok);
                copy_h2d(kv.v_f16, sizeof(__half), strata::ink::kInkKVDim, pc.swa_v, ov);
            } else {
                const size_t v_stride = (kv.kv_fmt == 3) ? (strata::ink::kInkKVDim / 2) : strata::ink::kInkKVDim;
                copy_h2d(kv.k_f8, 1, strata::ink::kInkKVDim, pc.swa_k, ok);
                copy_h2d(kv.v_f8, 1, v_stride, pc.swa_v, ov);
                copy_h2d(kv.k_sc, sizeof(float), strata::ink::kInkKVHeads, pc.swa_ksc, oks);
                copy_h2d(kv.v_sc, sizeof(float), strata::ink::kInkKVHeads, pc.swa_vsc, ovs);
            }
        }
        if (pc.has_ckpt) prompt_ckpts_[dst_slot] = pc.ckpt;
        INK_CK(cudaStreamSynchronize(runner_->st));
        out_prefix = pc.full_prefix;
        return best_len;
    }

    void snapshot_slot(int slot) override {
        if (!initialized_ || slot < 0 || slot >= max_slots_ || model_.ls_active || !d_sconv_snap_) return;
        strata::ink::k_ink_sconv_slot_copy<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
            runner_->d_sconv_pool_arr, d_sconv_snap_, slot, runner_->max_slots, true);
        snap_active_[slot] = true;
        snap_M_[slot] = 0;
        if (slot == tree_snap_slot_) { tree_snap_ready_ = false; tree_snap_slot_ = -1; }
    }

    void rollback_slot(int slot, int keep_len) override {
        if (!initialized_ || slot < 0 || slot >= max_slots_ || model_.ls_active || !d_sconv_snap_) return;
        if (snap_active_[slot]) {
            const int n_keep = std::max(0, std::min(snap_M_[slot], keep_len - snap_p0_[slot]));
            strata::ink::k_ink_sconv_slot_copy<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
                runner_->d_sconv_pool_arr, d_sconv_snap_, slot, runner_->max_slots, false);
            if (n_keep > 0) {
                int32_t path[16];
                for (int i = 0; i < n_keep; ++i) path[i] = i;
                INK_CK(cudaMemcpyAsync(runner_->d_acc_path, path, (size_t)n_keep * 4, cudaMemcpyHostToDevice, runner_->st));
                strata::ink::k_ink_commit_sconv_all48<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
                    runner_->d_sconv_pool_arr, runner_->d_stage_sconv, runner_->d_acc_path, n_keep, slot, runner_->max_slots, runner_->tree_cap);
            }
            snap_active_[slot] = false;
            return;
        }
        if (slot == tree_snap_slot_ && tree_snap_ready_) {
            // Exact multi-branch tree rewind on early EOS / stop_tok / anti-loop for ANY slot!
            const int n_keep = std::max(0, std::min(tree_snap_M_, keep_len - tree_snap_p0_));
            strata::ink::k_ink_sconv_slot_copy<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
                runner_->d_sconv_pool_arr, d_sconv_snap_, slot, runner_->max_slots, false);
            if (n_keep > 0) {
                INK_CK(cudaMemcpyAsync(runner_->d_acc_path, tree_snap_path_, (size_t)n_keep * 4, cudaMemcpyHostToDevice, runner_->st));
                strata::ink::k_ink_commit_sconv_all48<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
                    runner_->d_sconv_pool_arr, runner_->d_stage_sconv, runner_->d_acc_path, n_keep, slot, runner_->max_slots, runner_->tree_cap);
            }
            tree_snap_ready_ = false;
            tree_snap_slot_ = -1;
        }
    }

    bool forward_batch(
        const StepBatch& batch,
        float* logits_out,
        TapCapture* taps_out,
        std::string& err) override {
        if (!initialized_) {
            err = "CUDA backend not initialized";
            return false;
        }
        const int N = batch.n_tokens;
        if (N <= 0) return true;
        // Defensive KV position bounds check + elastic global KV growth (fixes #6590B CUDA error 700 & CA1JEeAx!)
        int max_pos_req = 0;
        for (int i = 0; i < N; ++i) {
            if (batch.pos[i] < 0 || batch.pos[i] >= eff_max_ctx_) {
                err = "CUDA KV position " + std::to_string(batch.pos[i]) + " out of bounds [0, " + std::to_string(eff_max_ctx_) + ")";
                return false;
            }
            if (batch.pos[i] > max_pos_req) max_pos_req = batch.pos[i];
        }
        if (!runner_->ensure_global_kv_cap(max_pos_req + 1)) {
            err = "VRAM exhausted growing elastic global KV cache to " + std::to_string(max_pos_req + 1) + " tokens";
            return false;
        }
        tree_snap_ready_ = false;
        tree_snap_slot_ = -1;
        const int V = model_.man.c.vocab_unpadded;

        // Pre-compute packed output row index for every token with want_logits[i] != 0
        std::vector<int> out_row(N, -1);
        int total_want = 0;
        for (int i = 0; i < N; ++i) {
            if (batch.want_logits[i]) out_row[i] = total_want++;
        }

        if (taps_out) {
            for (int t = 0; t < 4; ++t) taps_out->taps[t].assign((size_t)N * strata::ink::kInkHidden, 0.0f);
        }

        // Helper: extract wanted logits rows from runner_->d_h_norm[0..M-1] into logits_out
        auto emit_selected_logits = [&](const std::vector<int>& local_idx, const std::vector<int>& dst_rows) {
            const int nw = (int)local_idx.size();
            if (nw == 0 || !logits_out) return;
            const float* h_src = runner_->d_h_norm;
            if (nw == 1) {
                h_src = runner_->d_h_norm + (size_t)local_idx[0] * strata::ink::kInkHidden;
            } else {
                bool contiguous_0 = true;
                for (int k = 0; k < nw; ++k) if (local_idx[k] != k) { contiguous_0 = false; break; }
                if (!contiguous_0) {
                    INK_CK(cudaMemcpyAsync(d_sel_idx_, local_idx.data(), (size_t)nw * 4, cudaMemcpyHostToDevice, runner_->st));
                    strata::ink::k_ink_gather_rows<<<nw, 256, 0, runner_->st>>>(runner_->d_h_norm, d_sel_idx_, d_h_sel_, nw);
                    h_src = d_h_sel_;
                }
            }
            runner_->head_logits_from(h_src, nw);
            // Use pinned host staging buffer for full PCIe 5.0 DMA bandwidth (~50 GB/s vs ~12 GB/s pageable)!
            ensure_pinned_logits(nw, V);
            INK_CK(cudaMemcpyAsync(h_logits_pin_, runner_->d_logits,
                                   (size_t)nw * V * sizeof(float), cudaMemcpyDeviceToHost, runner_->st));
            INK_CK(cudaStreamSynchronize(runner_->st));
            bool contiguous_dst = true;
            for (int k = 1; k < nw; ++k) if (dst_rows[k] != dst_rows[k - 1] + 1) { contiguous_dst = false; break; }
            if (contiguous_dst) {
                std::memcpy(logits_out + (size_t)dst_rows[0] * V, h_logits_pin_, (size_t)nw * V * sizeof(float));
            } else {
                for (int k = 0; k < nw; ++k) {
                    std::memcpy(logits_out + (size_t)dst_rows[k] * V,
                                h_logits_pin_ + (size_t)k * V, (size_t)V * sizeof(float));
                }
            }
        };

        auto copy_host_taps = [&](const std::vector<int>& orig_indices) {
            if (!taps_out) return;
            const int M = (int)orig_indices.size();
            for (int t = 0; t < 4; ++t) {
                std::vector<float> tmp((size_t)M * strata::ink::kInkHidden);
                INK_CK(cudaMemcpyAsync(tmp.data(), runner_->d_taps[t], tmp.size() * 4, cudaMemcpyDeviceToHost, runner_->st));
                INK_CK(cudaStreamSynchronize(runner_->st));
                for (int k = 0; k < M; ++k) {
                    std::memcpy(taps_out->taps[t].data() + (size_t)orig_indices[k] * strata::ink::kInkHidden,
                                tmp.data() + (size_t)k * strata::ink::kInkHidden,
                                strata::ink::kInkHidden * sizeof(float));
                }
            }
        };

        // Helper: run a contiguous single-slot sequence (chunked to runner_->max_batch if needed!)
        auto run_single_slot_seq = [&](int slot, const std::vector<int>& idxs) {
            const int total_m = (int)idxs.size();
            int off = 0;
            while (off < total_m) {
                const int M = std::min(total_m - off, runner_->max_batch);
                const int p0 = batch.pos[idxs[off]];
                std::vector<int32_t> toks(M);
                std::vector<uint8_t> is_img(M, 0);
                bool any_img = false;
                for (int k = 0; k < M; ++k) {
                    const int oi = idxs[off + k];
                    toks[k] = batch.token_ids[oi];
                    if (batch.img_embeds && oi < (int)batch.img_embed_idx.size() && batch.img_embed_idx[oi] >= 0) {
                        is_img[k] = 1;
                        any_img = true;
                    }
                }
                if (any_img) {
                    std::vector<float> img_flat((size_t)M * strata::ink::kInkHidden, 0.0f);
                    for (int k = 0; k < M; ++k) {
                        if (is_img[k]) {
                            const int img_r = batch.img_embed_idx[idxs[off + k]];
                            std::memcpy(img_flat.data() + (size_t)k * strata::ink::kInkHidden,
                                        batch.img_embeds + (size_t)img_r * strata::ink::kInkHidden,
                                        strata::ink::kInkHidden * sizeof(float));
                        }
                    }
                    INK_CK(cudaMemcpyAsync(runner_->d_is_img, is_img.data(), M, cudaMemcpyHostToDevice, runner_->st));
                    INK_CK(cudaMemcpyAsync(runner_->d_img_emb, img_flat.data(), img_flat.size() * 4, cudaMemcpyHostToDevice, runner_->st));
                    runner_->has_img_step = true;
                } else {
                    runner_->has_img_step = false;
                }

                const bool want_taps = (taps_out != nullptr) ||
                                       (batch.capture_taps && dspark_ && dspark_->ready && slot >= 0 && slot < dspark_->n_slots);

                // If snapshot_slot(slot) is active for DSpark verify (M <= 16, no images):
                // run forward_tree_verify (stages ShortConv + KV) & commit all M tokens so rollback_slot can replay exact n_keep!
                if (snap_active_[slot] && !any_img && M <= 16 && total_m <= 16) {
                    strata::ink::InkTreeSpec tr{};
                    tr.M = M;
                    for (int k = 0; k < M; ++k) {
                        tr.tok[k] = toks[k];
                        tr.parent[k] = (int8_t)(k - 1);
                        tr.depth[k] = (uint8_t)k;
                    }
                    tr.build();
                    runner_->forward_tree_verify(tr, p0, slot, want_taps);
                    int32_t path[16];
                    for (int k = 0; k < M; ++k) path[k] = k;
                    INK_CK(cudaMemcpyAsync(runner_->d_acc_path, path, (size_t)M * 4, cudaMemcpyHostToDevice, runner_->st));
                    strata::ink::k_ink_commit_sconv_all48<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
                        runner_->d_sconv_pool_arr, runner_->d_stage_sconv, runner_->d_acc_path, M, slot, runner_->max_slots, runner_->tree_cap);
                    strata::ink::k_ink_commit_kv_all48<<<dim3(strata::ink::kInkVisits, strata::ink::kInkKVHeads), 128, 0, runner_->st>>>(
                        runner_->d_kv_desc_arr, runner_->d_stage_k, runner_->d_stage_v, runner_->d_acc_path, p0, M, slot, runner_->tree_cap);
                    snap_p0_[slot] = p0;
                    snap_M_[slot] = M;
                } else {
                    runner_->forward_seq(toks.data(), p0, M, slot, want_taps);
                }
                runner_->has_img_step = false;

                if (batch.capture_taps && dspark_ && dspark_->ready && slot >= 0 && slot < dspark_->n_slots && p0 + M <= dspark_->max_ctx) {
                    if (dspark_->select_slot(slot) && dspark_->ensure_ctx_cap(p0 + M)) {
                        dspark_->ingest_taps(p0, M);
                        dspark_valid_[slot] = true;
                    }
                }
                if (taps_out) {
                    std::vector<int> slice(idxs.begin() + off, idxs.begin() + off + M);
                    copy_host_taps(slice);
                }

                std::vector<int> loc_idx, dst_rows;
                for (int k = 0; k < M; ++k) {
                    const int oi = idxs[off + k];
                    if (out_row[oi] >= 0) { loc_idx.push_back(k); dst_rows.push_back(out_row[oi]); }
                }
                emit_selected_logits(loc_idx, dst_rows);
                off += M;
            }
        };

        // Partition tokens by slot count:
        // - Distinct 1-token-per-slot items with no images -> ONE batched CUDA-Graph forward_batched(B) call!
        // - Multi-token or image-bearing slot runs -> run_single_slot_seq(slot, idxs)!
        std::unordered_map<int, std::vector<int>> by_slot;
        std::vector<int> slot_order;
        for (int i = 0; i < N; ++i) {
            int s = batch.slot_ids[i];
            if (by_slot.find(s) == by_slot.end()) slot_order.push_back(s);
            by_slot[s].push_back(i);
        }

        // Fast-path A: Single slot (prefill, M=1 decode, or DSpark verify)
        if (slot_order.size() == 1) {
            const auto& idxs0 = by_slot[slot_order[0]];
            const bool is_m1 = (idxs0.size() == 1);
            if (prof_mode_) {
                runner_->prof_enabled = is_m1;
                if (is_m1) ++prof_steps_;
            }
            run_single_slot_seq(slot_order[0], idxs0);
            if (prof_mode_) runner_->prof_enabled = false;
            INK_CK(cudaStreamSynchronize(runner_->st));
            return true;
        }

        // Fast-path B: Separate 1-token-per-slot decode items (coalesced into 1 forward_batched!) and multi-token prefill runs!
        std::vector<int> dec_orig;
        std::vector<int32_t> dec_toks, dec_slots, dec_pos;
        std::vector<int> multi_slots;
        for (int s : slot_order) {
            const auto& idxs = by_slot[s];
            const bool is_img = (batch.img_embeds && idxs[0] < (int)batch.img_embed_idx.size() && batch.img_embed_idx[idxs[0]] >= 0);
            if (idxs.size() == 1 && !is_img && !snap_active_[s]) {
                dec_orig.push_back(idxs[0]);
                dec_toks.push_back(batch.token_ids[idxs[0]]);
                dec_slots.push_back(s);
                dec_pos.push_back(batch.pos[idxs[0]]);
            } else {
                multi_slots.push_back(s);
            }
        }

        if (!dec_orig.empty()) {
            const int B = (int)dec_orig.size();
            bool any_ds = false;
            if (batch.capture_taps && dspark_ && dspark_->ready) {
                for (int k = 0; k < B; ++k) {
                    if (dec_slots[k] >= 0 && dec_slots[k] < dspark_->n_slots && dspark_valid_[dec_slots[k]]) {
                        any_ds = true;
                        break;
                    }
                }
            }
            const bool want_taps = (taps_out != nullptr) || any_ds;
            runner_->has_img_step = false;
            runner_->forward_batched(dec_toks.data(), dec_slots.data(), dec_pos.data(), B, want_taps);
            if (any_ds) {
                for (int k = 0; k < B; ++k) {
                    const int sl = dec_slots[k];
                    const int ps = dec_pos[k];
                    if (sl >= 0 && sl < dspark_->n_slots && dspark_valid_[sl] && ps + 1 <= dspark_->max_ctx) {
                        if (dspark_->select_slot(sl) && dspark_->ensure_ctx_cap(ps + 1)) {
                            float* row_taps[4] = {
                                runner_->d_taps[0] + (size_t)k * strata::ink::kInkHidden,
                                runner_->d_taps[1] + (size_t)k * strata::ink::kInkHidden,
                                runner_->d_taps[2] + (size_t)k * strata::ink::kInkHidden,
                                runner_->d_taps[3] + (size_t)k * strata::ink::kInkHidden,
                            };
                            dspark_->ingest_taps_from(row_taps, ps, 1);
                        }
                    }
                }
            }
            if (taps_out) copy_host_taps(dec_orig);
            std::vector<int> loc_idx, dst_rows;
            for (int k = 0; k < B; ++k) {
                const int oi = dec_orig[k];
                if (out_row[oi] >= 0) { loc_idx.push_back(k); dst_rows.push_back(out_row[oi]); }
            }
            emit_selected_logits(loc_idx, dst_rows);
        }

        for (int s : multi_slots) {
            run_single_slot_seq(s, by_slot[s]);
        }

        INK_CK(cudaStreamSynchronize(runner_->st));
        return true;
    }

    int dspark_draft(
        int slot,
        int32_t anchor_tok,
        int anchor_pos,
        int max_draft,
        int32_t* out_draft_ids,
        std::string& /*err*/) override {
        if (!initialized_ || model_.ls_active || !dspark_ || !dspark_->ready ||
            slot < 0 || slot >= dspark_->n_slots || !dspark_valid_[slot]) return 0;
        if (anchor_pos <= 0 || anchor_pos + 8 >= eff_max_ctx_ || anchor_pos + 8 >= dspark_->max_ctx) return 0;
        if (!dspark_->select_slot(slot)) return 0;
        if (!runner_->ensure_global_kv_cap(anchor_pos + 8) || !dspark_->ensure_ctx_cap(anchor_pos + 8)) return 0;
        int32_t ids7[8] = {};
        float conf7[8] = {};
        dspark_->draft_block8(anchor_tok, anchor_pos, ids7, conf7);
        const int cap = std::max(0, std::min(7, max_draft));
        if (cap <= 0) return 0;
        // Sparse-MoE Bayes-Optimal Adaptive Draft Length (128 experts, Top-8):
        // Includes k=0 (skip draft!) and calibrates MoE bandwidth ratio for Q8_0 vs 4-bit SF4!
        const double moe_ratio = has_q5_planar_ ? 4.4 : (has_q4k_planar_ ? 5.0 : (has_q8_planar_ ? 7.5 : 4.2));
        const double cal = std::max(0.20, std::min(1.15, (double)dspark_cal_));
        double best_rate = 1.0 / (1.0 + moe_ratio * (1.0 / 16.0));
        int best_nd = 0;
        double cum_p = 1.0;
        double e_tok = 1.0;
        for (int k = 1; k <= cap; ++k) {
            cum_p *= std::max(0.0, std::min(1.0, (double)conf7[k - 1] * cal));
            e_tok += cum_p;
            const double exp_frac = 1.0 - std::pow(15.0 / 16.0, (double)(k + 1));
            const double rate = e_tok / (1.04 + moe_ratio * exp_frac);
            if (rate > best_rate) { best_rate = rate; best_nd = k; }
        }
        for (int i = 0; i < best_nd; ++i) out_draft_ids[i] = ids7[i];
        return best_nd;
    }

    int dspark_spec_step_greedy(
        int slot,
        int32_t anchor_tok,
        int anchor_pos,
        int max_emit,
        int32_t* out_emitted,
        int* out_drafted,
        std::string& /*err*/) override {
        if (!initialized_ || model_.ls_active || !dspark_ || !dspark_->ready ||
            slot < 0 || slot >= dspark_->n_slots || !dspark_valid_[slot]) return 0;
        if (anchor_pos <= 0 || anchor_pos + 12 >= eff_max_ctx_ || anchor_pos + 12 >= dspark_->max_ctx || max_emit < 1 || !out_emitted) return 0;
        if (!dspark_->select_slot(slot)) return 0;
        if (!runner_->ensure_global_kv_cap(anchor_pos + 12) || !dspark_->ensure_ctx_cap(anchor_pos + 12)) return 0;

        // 1. True W=4 Multi-Branch Sparse-MoE Bayes-Optimal Adaptive Beam Tree (with M=1 early-exit & online agreement calibration!)
        strata::ink::InkTreeSpec tr{};
        float moe_ratio = has_q5_planar_ ? 4.4f : (has_q4k_planar_ ? 5.0f : (has_q8_planar_ ? 7.5f : 4.2f));
        int max_nodes = std::min((has_q8_planar_ && !has_q5_planar_) ? 10 : 12, runner_->tree_cap);
        if (const char* mr = std::getenv("STRATA_INK_MOE_RATIO"); mr && mr[0]) moe_ratio = std::max(1.0f, (float)std::atof(mr));
        if (const char* mn = std::getenv("STRATA_INK_MAX_NODES"); mn && mn[0]) max_nodes = std::max(1, std::min(runner_->tree_cap, std::atoi(mn)));
        float exp_acc = 0.0f;
        dspark_->draft_beam_tree(anchor_tok, anchor_pos, /*beam_w=*/4, max_nodes, tr, moe_ratio, dspark_cal_, &exp_acc);

        // 1b. Confidence-gated M=1 fast-path: skip tree verify completely when draft gain < M=1!
        if (tr.M <= 1) {
            runner_->has_img_step = false;
            runner_->forward_seq(&anchor_tok, anchor_pos, 1, slot, true);
            int32_t tok_next = 0;
            runner_->head_argmax_exact(1, &tok_next);
            dspark_->ingest_taps(anchor_pos, 1);
            out_emitted[0] = tok_next;
            tree_snap_ready_ = false;
            tree_snap_slot_ = -1;
            // Gently relax calibration back upward over time so high-agreement spans re-engage drafting immediately
            dspark_cal_ = dspark_cal_ * 0.985f + 0.015f * 0.90f;
            if (out_drafted) *out_drafted = 0;
            return 1;
        }

        // 2. Snapshot slot ShortConv pre-verify state (2.5 us) for exact mid-tree EOS rollback if needed!
        strata::ink::k_ink_sconv_slot_copy<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
            runner_->d_sconv_pool_arr, d_sconv_snap_, slot, runner_->max_slots, true);

        // 3. Single CUDA-Graph 48-visit tree verify + exact GPU screened argmax (ZERO 6.4 MB logits D2H!)
        runner_->forward_tree_verify(tr, anchor_pos, slot, true);
        int32_t target_next[strata::ink::kInkMaxTree] = {};
        runner_->head_argmax_exact(tr.M, target_next);

        // 4. Exact greedy tree walk (clamped to min(max_emit, 8))
        const int emit_cap = std::min(max_emit, 8);
        int32_t path[strata::ink::kInkMaxTree] = {};
        int n_emit = 0;
        int cur_node = 0;
        while (n_emit < emit_cap) {
            path[n_emit] = cur_node;
            const int32_t tok_next = target_next[cur_node];
            out_emitted[n_emit++] = tok_next;
            int next_child = -1;
            for (int j = cur_node + 1; j < tr.M; ++j) {
                if (tr.parent[j] == cur_node && tr.tok[j] == tok_next) {
                    next_child = j;
                    break;
                }
            }
            if (next_child >= 0) cur_node = next_child;
            else break;
        }

        // 4b. Online EMA agreement calibration (adapts automatically to abliterated / Chinese vs English / code!)
        if (exp_acc > 0.25f) {
            const float obs = std::max(0.15f, std::min(1.15f, (float)(n_emit - 1) / exp_acc));
            dspark_cal_ = std::max(0.25f, std::min(1.10f, dspark_cal_ * 0.88f + obs * 0.12f));
        }

        // 5. Commit ONLY the accepted tree path across all 48 visits (2 launches) + compact & ingest DSpark taps!
        INK_CK(cudaMemcpyAsync(runner_->d_acc_path, path, (size_t)n_emit * 4, cudaMemcpyHostToDevice, runner_->st));
        strata::ink::k_ink_commit_sconv_all48<<<dim3(strata::ink::kInkVisits, 4), 256, 0, runner_->st>>>(
            runner_->d_sconv_pool_arr, runner_->d_stage_sconv, runner_->d_acc_path, n_emit, slot, runner_->max_slots, runner_->tree_cap);
        strata::ink::k_ink_commit_kv_all48<<<dim3(strata::ink::kInkVisits, strata::ink::kInkKVHeads), 128, 0, runner_->st>>>(
            runner_->d_kv_desc_arr, runner_->d_stage_k, runner_->d_stage_v, runner_->d_acc_path, anchor_pos, n_emit, slot, runner_->tree_cap);
        for (int t = 0; t < 4; ++t) {
            strata::ink::k_ink_compact_taps<<<n_emit, 256, 0, runner_->st>>>(
                runner_->d_taps[t], runner_->d_taps_compact[t], runner_->d_acc_path, n_emit);
        }
        dspark_->ingest_taps_from(runner_->d_taps_compact, anchor_pos, n_emit);

        tree_snap_ready_ = true;
        tree_snap_slot_ = slot;
        tree_snap_p0_ = anchor_pos;
        tree_snap_M_ = n_emit;
        for (int i = 0; i < n_emit; ++i) tree_snap_path_[i] = path[i];
        if (out_drafted) *out_drafted = tr.M - 1;
        return n_emit;
    }

    bool selfcheck(std::string& err) override {
        cudaDeviceProp prop{};
        cudaError_t ce = cudaGetDeviceProperties(&prop, gpu_id_);
        if (ce != cudaSuccess) {
            err = std::string("CUDA device query failed: ") + cudaGetErrorString(ce);
            return false;
        }
        // Verify SITU + softcap + basic device execution
        float* d_tmp = strata::ink::dalloc<float>(64);
        std::vector<float> h_in(64), h_out(64);
        for (int i = 0; i < 64; ++i) h_in[i] = (float)(i - 32) * 1.5f;
        INK_CK(cudaMemcpy(d_tmp, h_in.data(), 64 * 4, cudaMemcpyHostToDevice));
        strata::ink::k_ink_softcap<<<1, 256>>>(d_tmp, 64, 30.0f);
        INK_CK(cudaMemcpy(h_out.data(), d_tmp, 64 * 4, cudaMemcpyDeviceToHost));
        INK_CK(cudaFree(d_tmp));
        for (int i = 0; i < 64; ++i) {
            float ref = 30.0f * std::tanh(h_in[i] / 30.0f);
            if (std::fabs(h_out[i] - ref) > 1e-4f) {
                err = "CUDA softcap selfcheck mismatch";
                return false;
            }
        }
        return true;
    }

private:
    void ensure_pinned_logits(int nw, int V) {
        if (nw <= h_logits_cap_ && h_logits_pin_) return;
        if (h_logits_pin_) { cudaFreeHost(h_logits_pin_); h_logits_pin_ = nullptr; }
        h_logits_cap_ = std::max(nw, 8);
        h_logits_pin_ = strata::ink::halloc_pinned<float>((size_t)h_logits_cap_ * V);
    }

    void cleanup() {
        if (prof_mode_ && runner_ && prof_steps_ > 0) {
            runner_->prof_print("InkCUDA", prof_steps_);
            prof_steps_ = 0;
        }
        if (vit_) { vit_->release(); vit_.reset(); }
        if (dspark_) { dspark_->free_all(); dspark_.reset(); }
        if (runner_) { runner_->free_all(); runner_.reset(); }
        if (d_sconv_snap_) { cudaFree(d_sconv_snap_); d_sconv_snap_ = nullptr; }
        if (d_h_sel_)      { cudaFree(d_h_sel_); d_h_sel_ = nullptr; }
        if (d_sel_idx_)    { cudaFree(d_sel_idx_); d_sel_idx_ = nullptr; }
        if (h_logits_pin_) { cudaFreeHost(h_logits_pin_); h_logits_pin_ = nullptr; h_logits_cap_ = 0; }
        model_.free_all();
        prompt_ckpts_.clear();
        park_cache_.clear();
        park_bytes_total_ = 0;
        dspark_valid_.clear();
        initialized_ = false;
    }

    struct PromptCkpt {
        bool valid = false;
        bool has_dspark = false;
        int seq_len = 0;
        int swa_start = 0;
        int swa_len = 0;
        std::vector<float> sconv;
        std::vector<uint8_t> swa_k, swa_v, swa_ksc, swa_vsc;
        std::vector<uint8_t> dspark_k, dspark_v;
        std::vector<float> dspark_frnn;
    };

    struct ParkedConv {
        std::vector<int32_t> full_prefix;
        int seq_len = 0;
        int swa_start = 0;
        int swa_len = 0;
        uint8_t kv_fmt = 0;
        uint64_t lru_tick = 0;
        size_t approx_bytes = 0;
        std::vector<float> sconv;
        std::vector<uint8_t> swa_k, swa_v, swa_ksc, swa_vsc;
        std::vector<uint8_t> glob_k, glob_v, glob_ksc, glob_vsc;
        bool has_dspark = false;
        int dspark_glob_len = 0;
        std::vector<uint8_t> dspark_swa_k, dspark_swa_v;
        std::vector<uint8_t> dspark_glob_k, dspark_glob_v;
        std::vector<float> dspark_frnn;
        bool has_ckpt = false;
        std::vector<int32_t> ckpt_prefix;
        PromptCkpt ckpt;
    };

    bool initialized_ = false;
    bool has_q8_planar_ = false;
    bool has_q4k_planar_ = false;
    bool has_q5_planar_ = false;
    float dspark_cal_ = 1.0f;
    bool prof_mode_ = false;
    int prof_steps_ = 0;
    int gpu_id_ = 0;
    int max_slots_ = 1;
    int eff_max_ctx_ = 4096;
    KvDtype kv_dtype_ = KvDtype::FP16;
    std::string dev_info_;

    strata::ink::InkCudaModel model_;
    std::unique_ptr<strata::ink::InkCudaRunner> runner_;
    std::unique_ptr<strata::ink::InkDSpark> dspark_;
    std::unique_ptr<strata::ink::InkVisionCuda> vit_;
    std::string vit_path_;
    bool vit_planned_ = false;
    double vit_idle_s_ = 0.0;
    std::chrono::steady_clock::time_point vit_last_{};
    float* d_sconv_snap_ = nullptr;
    float* d_h_sel_ = nullptr;
    int32_t* d_sel_idx_ = nullptr;
    float* h_logits_pin_ = nullptr;
    int h_logits_cap_ = 0;
    std::vector<bool> slot_alloc_;
    std::vector<bool> snap_active_;
    std::vector<int> snap_p0_;
    std::vector<int> snap_M_;
    std::vector<bool> dspark_valid_;
    std::vector<PromptCkpt> prompt_ckpts_;
    std::vector<ParkedConv> park_cache_;
    size_t park_bytes_total_ = 0;
    uint64_t park_lru_tick_ = 0;
    bool tree_snap_ready_ = false;
    int tree_snap_slot_ = -1;
    int tree_snap_p0_ = 0;
    int tree_snap_M_ = 0;
    int32_t tree_snap_path_[strata::ink::kInkMaxTree] = {};
};

std::unique_ptr<InkBackend> make_cuda_backend() {
    return std::make_unique<InkCudaBackend>();
}

}  // namespace ink2
