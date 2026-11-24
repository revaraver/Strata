"""Shared model profiles ("分身模型") with external file persistence and per-profile thinking policy.

A profile shares the loaded engine under an additional model name and overrides thinking on/off,
reasoning_effort, and/or reasoning_budget_tokens. When a run config specifies
`model_profiles_file` (e.g. D:\\git\\Strata-data\\shared-profiles.json), profiles are loaded from
and saved back to that shared file so edits from the Web UI immediately apply across all model configs.
"""
from __future__ import annotations

import json
from pathlib import Path

from strata_control import atomic as _atomic_mod

THINKING_MODES = ("inherit", "off", "on")
EFFORT_MODES = ("auto", "none", "low", "medium", "high")


def clean_model_profiles(profiles, base_model=None, aliases=None) -> list[dict] | None:
    """Validate and normalize a list of profile objects; returns None if empty."""
    if profiles is None:
        return None
    if not isinstance(profiles, list):
        raise ValueError(f"model_profiles: expected a list of profile objects; got {profiles!r}")
    taken = {x.strip() for x in (aliases or []) if isinstance(x, str) and x.strip()}
    if isinstance(base_model, str) and base_model.strip():
        taken.add(base_model.strip())
    out: list[dict] = []
    for i, item in enumerate(profiles):
        if not isinstance(item, dict):
            raise ValueError(f"model_profiles[{i}]: expected an object; got {item!r}")
        name = item.get("name")
        if not isinstance(name, str) or not name.strip() or len(name.strip()) > 128:
            raise ValueError(f"model_profiles[{i}].name: expected 1..128 characters; got {name!r}")
        name = name.strip()
        if name in taken:
            raise ValueError(f"model_profiles[{i}].name: {name!r} collides with model_name, aliases, or another profile")
        taken.add(name)
        thinking = item.get("thinking", "inherit")
        if thinking is None or thinking == "":
            thinking = "inherit"
        if thinking not in THINKING_MODES:
            raise ValueError(f"model_profiles[{i}].thinking: expected inherit/off/on; got {thinking!r}")
        prof: dict = {"name": name, "thinking": thinking}
        effort = item.get("reasoning_effort")
        if effort not in (None, ""):
            if not isinstance(effort, str) or effort.strip().lower() not in EFFORT_MODES:
                raise ValueError(f"model_profiles[{i}].reasoning_effort: expected auto/none/low/medium/high; got {effort!r}")
            prof["reasoning_effort"] = effort.strip().lower()
        budget = item.get("reasoning_budget_tokens")
        if budget not in (None, ""):
            if isinstance(budget, float) and budget.is_integer():
                budget = int(budget)
            if isinstance(budget, bool) or not isinstance(budget, int) or budget < 0:
                raise ValueError(f"model_profiles[{i}].reasoning_budget_tokens: expected integer >= 0; got {budget!r}")
            prof["reasoning_budget_tokens"] = budget
        out.append(prof)
    return out or None


def profiles_file_path(cfg: dict, config_path: str | Path) -> Path | None:
    """Resolve `model_profiles_file` relative to the config file when non-empty."""
    raw = cfg.get("model_profiles_file")
    if not isinstance(raw, str) or not raw.strip():
        return None
    p = Path(raw.strip())
    return p if p.is_absolute() else (Path(config_path).resolve().parent / p)


def load_into_config(cfg: dict, config_path: str | Path) -> dict:
    """If `model_profiles_file` is configured and exists, populate `cfg['model_profiles']` from it."""
    pfile = profiles_file_path(cfg, config_path)
    if pfile is None or not pfile.is_file():
        return cfg
    ext = json.loads(pfile.read_text(encoding="utf-8-sig"))
    if isinstance(ext, dict) and isinstance(ext.get("model_profiles"), list):
        ext = ext["model_profiles"]
    if not isinstance(ext, list):
        raise ValueError(f"{pfile.name} must contain a JSON list or {{\"model_profiles\": [...]}}")
    cfg = dict(cfg)
    cfg["model_profiles"] = ext
    return cfg


def prepare_for_save(cfg: dict, config_path: str | Path) -> dict:
    """Persist profiles to `model_profiles_file` (when set) and return the per-model config dict to save."""
    pfile = profiles_file_path(cfg, config_path)
    if pfile is None:
        return cfg
    profs = cfg.get("model_profiles")
    pfile.parent.mkdir(parents=True, exist_ok=True)
    tmp = pfile.with_name(pfile.name + ".tmp")
    tmp.write_text(json.dumps(profs if isinstance(profs, list) else [], ensure_ascii=False, indent=2) + "\n",
                   encoding="utf-8")
    _atomic_mod.replace(tmp, pfile)
    return {k: v for k, v in cfg.items() if k != "model_profiles"}


class ProfileRegistry:
    """Holds active profiles for a Service and applies per-profile overrides cleanly."""

    def __init__(self) -> None:
        self._profiles: dict[str, dict] = {}

    def set(self, profiles, base_model: str | None = None, aliases: list[str] | None = None) -> list[dict]:
        cleaned = clean_model_profiles(profiles, base_model, aliases) or []
        self._profiles = {p["name"]: dict(p) for p in cleaned}
        return cleaned

    @property
    def names(self) -> list[str]:
        return list(self._profiles.keys())

    def items(self):
        return self._profiles.items()

    def __bool__(self) -> bool:
        return bool(self._profiles)

    def __contains__(self, name: object) -> bool:
        return isinstance(name, str) and name in self._profiles

    def get(self, req) -> dict | None:
        asked = req.get("model") if isinstance(req, dict) else None
        return self._profiles.get(asked) if isinstance(asked, str) else None

    def budget_override(self, req) -> int | None:
        prof = self.get(req)
        if prof is not None and prof.get("reasoning_budget_tokens") is not None:
            return prof["reasoning_budget_tokens"]
        return None

    def apply_request_policy(self, req: dict, api: str) -> dict:
        """Apply profile thinking/effort policy onto a copy of `req` (OpenAI, Anthropic, or Responses)."""
        prof = self.get(req)
        if prof is None:
            return req
        thinking = prof.get("thinking", "inherit")
        raw_effort = prof.get("reasoning_effort")
        locked_effort = None if raw_effort in (None, "", "auto") else raw_effort
        effort = "none" if thinking == "off" else locked_effort
        if effort is None and thinking != "on":
            return req
        req = dict(req)
        if api == "openai":
            ctk = req.get("chat_template_kwargs")
            if isinstance(ctk, dict):
                ctk = {k: v for k, v in ctk.items() if k not in ("enable_thinking", "reasoning_effort")}
                if ctk:
                    req["chat_template_kwargs"] = ctk
                else:
                    req.pop("chat_template_kwargs", None)
            if effort is not None:
                req["reasoning_effort"] = effort
                req.pop("reasoning", None)
            elif thinking == "on":
                # Clear explicit off requests so model thinks normally
                if str(req.get("reasoning_effort") or "").lower() in ("none", "off", "false", "disabled", "minimal"):
                    req.pop("reasoning_effort", None)
                if isinstance(req.get("reasoning"), dict) and str(req["reasoning"].get("effort") or "").lower() in (
                        "none", "off", "false", "disabled", "minimal"):
                    req.pop("reasoning", None)
        elif api == "anthropic":
            if effort == "none":
                req["thinking"] = {"type": "disabled"}
                req.pop("output_config", None)
            elif effort is not None:
                req["output_config"] = {"effort": effort}
                req.pop("thinking", None)
            elif thinking == "on":
                if isinstance(req.get("thinking"), dict) and req["thinking"].get("type") == "disabled":
                    req.pop("thinking", None)
        elif api == "responses":
            if effort is not None:
                reasoning = dict(req.get("reasoning")) if isinstance(req.get("reasoning"), dict) else {}
                reasoning["effort"] = effort
                req["reasoning"] = reasoning
            elif thinking == "on":
                if isinstance(req.get("reasoning"), dict) and str(req["reasoning"].get("effort") or "").lower() in (
                        "none", "off", "false", "disabled", "minimal"):
                    r2 = dict(req["reasoning"])
                    r2.pop("effort", None)
                    req["reasoning"] = r2
        return req

    @staticmethod
    def profile_reasoning_levels(prof: dict, base_efforts) -> list[str]:
        """Compute `/v1/models` `supported_reasoning_levels` for a profile.

        - Locked off (`thinking == "off"`) or locked effort (`reasoning_effort` not empty/auto):
          returns `[]` so gateways like Magpie treat it as a fixed-policy model.
        - External-controlled (`reasoning_effort` empty or `"auto"`):
          * `thinking == "inherit"` -> full `base_efforts` (e.g. none/low/medium/high)
          * `thinking == "on"`      -> `base_efforts` without `"none"` (e.g. low/medium/high)
        """
        efforts = [str(e) for e in (base_efforts or ())]
        if not efforts:
            return []
        thinking = prof.get("thinking", "inherit")
        raw_effort = prof.get("reasoning_effort")
        if thinking == "off" or raw_effort not in (None, "", "auto"):
            return []
        if thinking == "on":
            return [e for e in efforts if e != "none"]
        return efforts

    def model_entries(self, base_entry: dict, base_model: str) -> list[dict]:
        """Expand /v1/models entries for each profile."""
        base_efforts = base_entry.get("supported_reasoning_levels")
        out: list[dict] = []
        for name, prof in self._profiles.items():
            entry = {**base_entry, "id": name, "profile_of": base_model, "strata_profile": dict(prof)}
            levels = self.profile_reasoning_levels(prof, base_efforts)
            if levels:
                entry["supported_reasoning_levels"] = levels
            else:
                entry.pop("supported_reasoning_levels", None)
            out.append(entry)
        return out
