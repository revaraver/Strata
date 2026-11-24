# Strata v0.2.20 (`0.1.66` + `local-v2`) 完整验收与 300W PLE 测速对比留档

- **测试时间**：2026-11-24
- **分支与构建**：`D:\git\Strata-v2`（`local-v2`），自编译 CUDA 13.0 (`sm_89`) `strata.exe` + `strata-vision.exe`（官方原版备份于 `engine/official-0.1.66/`）
- **硬件与条件**：RTX 4090 48GB（300W 功耗墙，经 `gpu-miner-guard` 租约暂停挖矿并解锁显存频率）、192 GB RAM（Windows Commit Limit 264.9 GB）
- **模型**：`Qwen3.8-Flash-Next-GSQ-RCO-abliterated-IQ3_S`（`parallel=2`，`--kv int8`，`--kv-resident 32768`，`--conversation-cache-mib 32768`）
- **原始数据**：`bench/results/2026-11-24-v2-e2e-and-ple-bench.json`

---

## 1. 功能实机端到端验收结果

| 功能项 | 结果 | 实测关键证据 |
| :--- | :---: | :--- |
| **思考强度/预算热生效 + 0 思考校验** | **PASS** | `POST /config` 热生效 `reasoning_effort` + `reasoning_budget_tokens`（无引擎重启）；`strata_compress` 实测 `reasoning_tokens=0`、输出 `42`，`/metrics` 最近请求准确记录 `model="strata_compress"`、`thinking_effort="none"`、`reasoning_tokens=0` |
| **Web 全页汉化 & `#monitor` 居中防遮挡** | **PASS** | `/web/ext-zh.js`（200 OK）与 `/api-monitor`（200 OK，全中文）；`serve.test_web_i18n` + `test_local_ext` + `test_runconfig` 28/28 通过 |
| **原生形态 B 3D 视频（`SVE2` + `VIDF`）+ 视觉用完即弃** | **PASS** | 2 秒 4 帧测试视频经 `strata-vision.exe` 融合为 2 组 3D 时间切片（`SVE2`，总输入仅 511 token），准确识别彩条与竖向条纹；`elastic_idle_s=0` 编码后立即卸载视觉进程归还 2 GB 显存（启动专家槽位由 14,756 增至 **16,620~16,793**） |
| **`device-park` 显存休眠 / 秒醒（无需 78 GB 锁页大内存）** | **PASS** | 同 PID（`1048844` → `1048844`）；`POST /unload` 休眠 **7.81 s**，整卡显存 **44,548 MiB → 3,508 MiB**（释放 **41.0 GB** 显存），锁页快照 **8.24 GB**（Commit 反而从 211.2 GB 降至 **178.7 GB**）；后续直接对 10,620 token 对话发请求，**5.13 s** 含唤醒并回答完成，KV 复用 **10,590 / 10,620（99.7%）**，准确复述 `X99-DELTA` |
| **完全卸载（`POST /unload?full=1`）** | **PASS** | 引擎进程干净退出，整卡显存降至 **2,793 MiB**，`parked=false` |

---

## 2. 300W 下三种 PLE 模式实测对比（验证「是否因 PLE 方案降速」）

测试条件完全一致：`strata_compress`、`temperature=0`、`max_tokens=512`、`parallel=2`，同卡 300W。

| 指标 | `direct`（当前：`STRATA_PLE_AUTO_RAM=0`） | `mmap`（`--ple-io mmap`） | **`ram`（`STRATA_PLE_AUTO_RAM=1`）** |
| :--- | ---: | ---: | ---: |
| **冷启动耗时** | 38.5 s | **35.3 s** | 81.3 s |
| **Windows Commit 占用** | **207.5 GB** / 264.9 GB | **209.7 GB** / 264.9 GB | 236.9 GB / 264.9 GB（仍余 28 GB） |
| **物理内存已用 / 可用** | 105.4 / 86.5 GB | **103.7 / 88.2 GB** | 130.7 / 61.1 GB |
| **`short_c1` TTFT** | 0.53 s | 0.21 s | **0.17 s**（快 68%） |
| **`short_c1` 引擎 Decode** | 114.8 t/s | 144.9 t/s（+26.2%） | **158.9 t/s（+38.4%）** |
| **`short_c1` 端到端吞吐** | 88.8 t/s | 137.1 t/s（+54.4%） | **150.8 t/s（+69.8%）** |
| **`ctx10k_c1` Prefill / TTFT** | 4,189 t/s（2.76 s） | 2,971 t/s（5.10 s，首次冷缺页） | **4,322 t/s（2.52 s）** |
| **`ctx10k_c1` 引擎 Decode** | 119.4 t/s | 129.1 t/s（+8.1%） | **144.4 t/s（+20.9%）** |
| **`short_c4` 4 并发总吞吐** | 126.0 t/s | 152.6 t/s（+21.1%） | **160.7 t/s（+27.5%）** |
| **300W 均值/峰值功耗 · 峰值温度** | 222–259W / 300W · 60°C | 229–276W / 300W · 59°C | 262–282W / 311W · 59°C |

### 核心结论
1. **你的体感完全正确**：`STRATA_PLE_AUTO_RAM=0`（`--ple-io direct`）在解码阶段每 token 都要发无缓冲 SSD 随机 4 KiB 读，导致单流 Decode 从 **158.9 t/s 跌到 114.8 t/s（-27.8%）**，10K 长上下文 Decode 从 **144.4 t/s 跌到 119.4 t/s（-17.3%）**，4 并发总吞吐从 **160.7 t/s 跌到 126.0 t/s（-21.6%）**。
2. **现在可以放心开回 `STRATA_PLE_AUTO_RAM=1`（`ram` 模式）**：因为新的 `device-park` 已不再依赖 78 GB 的 `shared_expert_arena: "mem:auto"`，配合 `STRATA_UNBUFFERED_LOAD=0`，即使把 17.5 GB PLE 留在内存里，物理内存仍空余 **61 GB**、Windows Commit 仅 **236.9 / 264.9 GB**（余 28 GB），且休眠时 Commit 还会再降 ~32 GB。
3. **若希望更低 Commit 且冷启更快（35s）**：可选 `--ple-io mmap`（Decode 144.9 t/s、4 并发 152.6 t/s、Commit 209.7 GB，仅首次冷 Prefill 略受缺页影响，热读后会接近 `ram`）。
