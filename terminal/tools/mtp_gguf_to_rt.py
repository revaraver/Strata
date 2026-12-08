"""Convert a llama.cpp-format Qwen4Exp MTP GGUF (blk.<L>.* + nextn.*) into Strata MtpDrafter runtime files (rt/).

Supports keeping experts in native Q8_0 (--experts q8_0) or quantizing experts to Q4_0 (--experts q4_0) for
half VRAM and ~2x faster draft MoE (zero output-distribution change under speculative verification).
"""
from __future__ import annotations
import argparse
import pathlib
import sys
import numpy as np

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import gguf_reader as G  # noqa: E402


def f32_to_bf16_bytes(arr: np.ndarray) -> bytes:
    u = arr.astype(np.float32).view(np.uint32)
    # Round-to-nearest-even F32 -> BF16
    rounding_bias = np.uint32(0x7FFF) + ((u >> np.uint32(16)) & np.uint32(1))
    bf16 = ((u + rounding_bias) >> np.uint32(16)).astype("<u2")
    return bf16.tobytes()


def dequant_q8_0_blocks(raw: np.ndarray) -> np.ndarray:
    b = raw.reshape(-1, 34)
    d = b[:, :2].copy().view(np.float16).astype(np.float32)
    qs = b[:, 2:].view(np.int8).astype(np.float32)
    return qs * d


def quant_q4_0_blocks(x: np.ndarray) -> bytes:
    x = x.reshape(-1, 32).astype(np.float32)
    idx = np.abs(x).argmax(axis=1)
    mx = x[np.arange(x.shape[0]), idx][:, None]
    d = mx / np.float32(-8.0)
    inv = np.where(d != 0, 1.0 / np.where(d != 0, d, 1.0), 0.0).astype(np.float32)
    q = np.minimum(15, np.trunc(x * inv + 8.5)).astype(np.uint8)
    packed = (q[:, :16] | (q[:, 16:] << 4)).astype(np.uint8)
    out = np.empty((x.shape[0], 18), dtype=np.uint8)
    out[:, :2] = d.astype(np.float16).view(np.uint8).reshape(-1, 2)
    out[:, 2:] = packed
    return out.tobytes()


def q8_0_to_q4_0_bytes(raw: np.ndarray) -> bytes:
    return quant_q4_0_blocks(dequant_q8_0_blocks(raw))


def tensor_bytes(mm: np.memmap, g: G.GGUFFile, t: G.TensorInfo) -> np.ndarray:
    n = t.expected_bytes()
    assert n is not None, f"cannot size {t.name}"
    return mm[g.data_start + t.offset: g.data_start + t.offset + n]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--gguf", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--experts", choices=("q8_0", "q4_0"), default="q8_0")
    a = ap.parse_args()

    src = pathlib.Path(a.gguf)
    out = pathlib.Path(a.out)
    out.mkdir(parents=True, exist_ok=True)

    g = G.GGUFFile(src)
    mm = np.memmap(src, dtype=np.uint8, mode="r")
    T = {t.name: t for t in g.tensors}

    # Find MTP layer index (e.g. blk.40.*)
    eh_keys = [k for k in T if k.endswith(".nextn.eh_proj.weight")]
    if len(eh_keys) != 1:
        raise ValueError(f"expected 1 nextn.eh_proj.weight tensor, found {eh_keys}")
    il = int(eh_keys[0].split(".")[1])
    pfx = f"blk.{il}."

    n_embd = int(g.metadata["qwen4exp.embedding_length"])
    n_ff = int(g.metadata["qwen4exp.expert_feed_forward_length"])
    n_expert = int(g.metadata["qwen4exp.expert_count"])
    print(f"MTP layer blk.{il}: n_embd={n_embd}, n_ff={n_ff}, n_expert={n_expert}, experts_out={a.experts}")

    # 1. Pack experts.bin + experts.txt
    gate_t = T[pfx + "ffn_gate_exps.weight"]
    up_t = T[pfx + "ffn_up_exps.weight"]
    down_t = T[pfx + "ffn_down_exps.weight"]
    assert gate_t.type_name == "Q8_0" and up_t.type_name == "Q8_0" and down_t.type_name == "Q8_0"

    gate_raw = tensor_bytes(mm, g, gate_t).reshape(n_expert, -1)
    up_raw = tensor_bytes(mm, g, up_t).reshape(n_expert, -1)
    down_raw = tensor_bytes(mm, g, down_t).reshape(n_expert, -1)

    if a.experts == "q8_0":
        gu_type, d_type = 8, 8
        gu_row = (n_embd // 32) * 34
        d_row = (n_ff // 32) * 34
    else:
        gu_type, d_type = 2, 2
        gu_row = (n_embd // 32) * 18
        d_row = (n_ff // 32) * 18
    blob_bytes = 2 * n_ff * gu_row + n_embd * d_row

    with open(out / "experts.bin", "wb") as f:
        for e in range(n_expert):
            if a.experts == "q8_0":
                part = gate_raw[e].tobytes() + up_raw[e].tobytes() + down_raw[e].tobytes()
            else:
                part = (
                    q8_0_to_q4_0_bytes(gate_raw[e])
                    + q8_0_to_q4_0_bytes(up_raw[e])
                    + q8_0_to_q4_0_bytes(down_raw[e])
                )
            assert len(part) == blob_bytes, (len(part), blob_bytes)
            f.write(part)

    (out / "experts.txt").write_text(
        f"format native\n"
        f"gu_type {gu_type}\n"
        f"d_type {d_type}\n"
        f"n_expert {n_expert}\n"
        f"n_embd {n_embd}\n"
        f"n_ff {n_ff}\n"
        f"blob_bytes {blob_bytes}\n",
        encoding="utf-8",
        newline="\n",
    )

    # 2. Pack dense.bin + dense.txt
    # Direct 1:1 mapping from GGUF blk.<il>.* (with virtual splits already applied) to Strata MtpDrafter names.
    # NOTE: GGUF norm weights already have Gemma (+1) folded in -> copy F32 verbatim without +1.
    dense_map = [
        ("pre_fc_norm_embedding.weight", pfx + "nextn.enorm.weight", "f32"),
        ("pre_fc_norm_hidden.weight", pfx + "nextn.hnorm.weight", "f32"),
        ("hyper_connection_mixer.hc_norm.weight", pfx + "nextn.hc_head_norm.weight", "f32"),
        ("hyper_connection_mixer.input_mix_weight_down.weight", pfx + "nextn.hc_head_down.weight", "bf16"),
        ("hyper_connection_mixer.input_mix_weight_up.weight", pfx + "nextn.hc_head_up.weight", "bf16"),
        ("attn_hyper_connection.hc_norm.weight", pfx + "hc_attn_norm.weight", "f32"),
        ("attn_hyper_connection.input_mix_weight_down.weight", pfx + "hc_attn_down.weight", "bf16"),
        ("attn_hyper_connection.input_mix_weight_up.weight", pfx + "hc_attn_up.weight", "bf16"),
        ("attn_hyper_connection.block_inject_weight.weight", pfx + "hc_attn_inject.weight", "bf16"),
        ("mlp_hyper_connection.hc_norm.weight", pfx + "hc_ffn_norm.weight", "f32"),
        ("mlp_hyper_connection.input_mix_weight_down.weight", pfx + "hc_ffn_down.weight", "bf16"),
        ("mlp_hyper_connection.input_mix_weight_up.weight", pfx + "hc_ffn_up.weight", "bf16"),
        ("mlp_hyper_connection.block_inject_weight.weight", pfx + "hc_ffn_inject.weight", "bf16"),
        ("mlp.gate.weight", pfx + "ffn_gate_inp.weight", "bf16"),
        ("mlp.shared_expert_gate.weight", pfx + "ffn_gate_inp_shexp.weight", "bf16"),
        ("mlp.shared_expert.gate_proj.weight", pfx + "ffn_gate_shexp.weight", "q8_0"),
        ("mlp.shared_expert.up_proj.weight", pfx + "ffn_up_shexp.weight", "q8_0"),
        ("mlp.shared_expert.down_proj.weight", pfx + "ffn_down_shexp.weight", "q8_0"),
        ("self_attn.q_proj.weight", pfx + "attn_q.weight", "q8_0"),
        ("self_attn.k_proj.weight", pfx + "attn_k.weight", "q8_0"),
        ("self_attn.v_proj.weight", pfx + "attn_v.weight", "q8_0"),
        ("self_attn.o_proj.weight", pfx + "attn_output.weight", "q8_0"),
        ("self_attn.q_norm.weight", pfx + "attn_q_norm.weight", "f32"),
        ("self_attn.k_norm.weight", pfx + "attn_k_norm.weight", "f32"),
    ]

    lines = []
    off = 0

    def emit(f, dst_name: str, kind: str, rows: int, cols: int, raw_bytes: bytes):
        nonlocal off
        pad = (-off) % 256
        if pad:
            f.write(b"\0" * pad)
            off += pad
        f.write(raw_bytes)
        lines.append(f"{dst_name} {kind} {rows} {cols} {off} {len(raw_bytes)}")
        off += len(raw_bytes)

    with open(out / "dense.bin", "wb") as f:
        # Split eh_proj [2*N, N] Q8_0 along ne0 (cols) into fc_embedding [N, N] + fc_hidden [N, N]
        eh_t = T[pfx + "nextn.eh_proj.weight"]
        assert eh_t.type_name == "Q8_0" and eh_t.shape == [2 * n_embd, n_embd], eh_t
        eh_row_bytes = (2 * n_embd // 32) * 34
        half_row_bytes = (n_embd // 32) * 34
        eh_mat = tensor_bytes(mm, g, eh_t).reshape(n_embd, eh_row_bytes)
        fc_emb_bytes = np.ascontiguousarray(eh_mat[:, :half_row_bytes]).tobytes()
        fc_hid_bytes = np.ascontiguousarray(eh_mat[:, half_row_bytes:]).tobytes()
        emit(f, "fc_embedding.weight", "q8_0", n_embd, n_embd, fc_emb_bytes)
        emit(f, "fc_hidden.weight", "q8_0", n_embd, n_embd, fc_hid_bytes)

        for dst_name, src_name, want_kind in dense_map:
            t = T[src_name]
            raw = tensor_bytes(mm, g, t)
            if len(t.shape) == 1:
                rows, cols = 1, int(t.shape[0])
            else:
                cols, rows = int(t.shape[0]), int(t.shape[1])

            if want_kind == "f32":
                assert t.type_name == "F32", (src_name, t.type_name)
                data = raw.tobytes()
            elif want_kind == "bf16":
                if t.type_name == "BF16":
                    data = raw.tobytes()
                elif t.type_name == "F32":
                    data = f32_to_bf16_bytes(raw.view(np.float32))
                else:
                    raise ValueError(f"unsupported bf16 conversion from {t.type_name} for {src_name}")
            elif want_kind == "q8_0":
                assert t.type_name == "Q8_0", (src_name, t.type_name)
                data = raw.tobytes()
            else:
                raise ValueError(want_kind)
            emit(f, dst_name, want_kind, rows, cols, data)

    (out / "dense.txt").write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")
    print(f"Wrote {out}: experts.bin={n_expert * blob_bytes / 1048576:.1f} MiB ({a.experts}), dense.bin={off / 1048576:.1f} MiB, {len(lines)} dense tensors")
    return 0


if __name__ == "__main__":
    sys.exit(main())
