"""VRAM presets persistence, revar_monitor metrics enrichment, and NVML per-process VRAM accounting."""
from __future__ import annotations

import json
from pathlib import Path

from strata_control import atomic as _atomic_mod

DEFAULT_PRESETS = {"fast": 47044, "mid": 24140, "zero": 16372, "unit": "occupy"}


class VramPresetsStore:
    """Thread-safe JSON store for `data/vram_presets.json` shared between Web UI and revar_monitor."""

    def __init__(self, path: str | Path) -> None:
        self.path = Path(path)

    def read(self) -> dict:
        try:
            data = json.loads(self.path.read_text(encoding="utf-8-sig"))
            if isinstance(data, dict):
                return data
        except (OSError, ValueError):
            pass
        return dict(DEFAULT_PRESETS)

    def write(self, payload: dict) -> dict:
        if not isinstance(payload, dict):
            raise ValueError("vram_presets: expected a JSON object")
        cleaned: dict = {}
        for key in ("fast", "mid", "zero"):
            val = payload.get(key)
            if val is not None:
                if isinstance(val, bool) or not isinstance(val, int) or val < 0:
                    raise ValueError(f"vram_presets.{key}: expected a non-negative integer MiB")
                cleaned[key] = val
        if payload.get("unit") == "occupy":
            cleaned["unit"] = "occupy"
        if not cleaned:
            raise ValueError("vram_presets: supply at least one of fast, mid, zero")
        current = self.read()
        merged = {**current, **cleaned}
        self.path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.path.with_name(self.path.name + ".tmp")
        tmp.write_text(json.dumps(merged, ensure_ascii=False), encoding="utf-8")
        _atomic_mod.replace(tmp, self.path)
        return merged


def strata_used_mib(svc) -> int | None:
    """NVML per-process VRAM held by Strata's engine & vision processes on the main GPU."""
    try:
        pids: set[int] = set()
        for obj in (getattr(svc, "engine", None), getattr(svc, "vision", None)):
            proc = getattr(obj, "proc", None) if obj is not None else None
            pid = getattr(proc, "pid", None) if proc is not None else None
            if pid:
                pids.add(int(pid))
        if not pids:
            return None
        nv = getattr(svc, "_local_strata_nvml", None)
        if nv is None:
            from serve.telemetry import _Nvml
            nv = _Nvml(int(getattr(svc, "gpu_index", 0) or 0))
            svc._local_strata_nvml = nv
        return nv.proc_mem_mib(pids) if nv.ok() and hasattr(nv, "proc_mem_mib") else None
    except Exception:
        return None


def _startup_reserve_mib(eng) -> int | None:
    """Read initial --vram-reserve-mib from engine spawn args when POST /v1/vram has not been called yet."""
    spawn = getattr(eng, "spawn", None)
    args = spawn[1] if isinstance(spawn, tuple) and len(spawn) > 1 and isinstance(spawn[1], list) else None
    if args and "--vram-reserve-mib" in args[:-1]:
        raw = str(args[args.index("--vram-reserve-mib") + 1])
        if raw.isdigit():
            return int(raw)
    return None


def enrich_metrics(svc, engine_dict: dict) -> dict:
    """Ensure `engine.vram.reserve_mib` and `engine.process_id` are exposed for revar_monitor & Web UI."""
    eng = getattr(svc, "engine", None)
    vram = dict(engine_dict.get("vram") or {})
    if "reserve_mib" not in vram:
        if getattr(svc, "vram_reserve_asked", False):
            reserve = getattr(svc, "vram_reserve", None)
        else:
            reserve = _startup_reserve_mib(eng)
            if reserve is None and hasattr(svc, "_engine_reserve"):
                reserve = svc._engine_reserve()
        if reserve is not None:
            vram["reserve_mib"] = int(reserve)
    if "elastic" not in vram and "vram_elastic" in engine_dict:
        vram["elastic"] = bool(engine_dict.get("vram_elastic"))
    if vram:
        engine_dict["vram"] = vram
    proc = getattr(eng, "proc", None) if eng is not None else None
    if proc is not None and getattr(proc, "pid", None):
        engine_dict["process_id"] = int(proc.pid)
    return engine_dict
