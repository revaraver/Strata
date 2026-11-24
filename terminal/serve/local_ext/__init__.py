"""Local Strata-v2 extensions: isolated, modular add-ons with minimal upstream hooks.

Modules:
- profiles: shared model_profiles ("分身模型") + model_profiles_file persistence & request policy.
- vram_panel: /v1/vram_presets sync with revar_monitor + NVML per-process VRAM + reserve_mib metrics.
- video: pure-Python (Form A) ffmpeg video -> timestamped frames expansion.
- translation / translation_text / reasoning_history / nmt_worker / translation_monitor:
  optional CPU INT8 reasoning translation pipeline and embedded monitor server.
- winjob: Windows Job Object kill-on-close containment for child processes.
"""
