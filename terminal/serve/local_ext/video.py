"""Pure-Python (Form A) video input: expands {"type":"video"|"video_url"} parts into timestamped frames.

Works directly with the official prebuilt Strata 0.1.66 engine & strata-vision.exe without C++ patches.
Frames are extracted via ffmpeg into a hashed temp cache so repeated turns in a conversation do not
re-run ffmpeg and benefit from Strata's image embedding hash cache.
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import time
import urllib.request
from pathlib import Path

DEFAULTS = {
    "fps": 2.0,
    "max_video_tokens": 32768,
    "max_frames": 64,
    "max_side": 1280,
    "ffmpeg": "ffmpeg",
    "ffprobe": "ffprobe",
    "timeout_s": 180,
    "native": True,
}

_CACHE_ROOT = Path(tempfile.gettempdir())


def _cfg(vcfg: dict | None) -> dict:
    out = dict(DEFAULTS)
    if isinstance(vcfg, dict):
        out.update({k: v for k, v in vcfg.items() if k in DEFAULTS and v is not None})
    return out


def find_tool(tool: str) -> str:
    """Resolve ffmpeg/ffprobe even when launched from a minimal .bat PATH."""
    found = shutil.which(tool)
    if found:
        return found
    roots = [
        Path(os.environ.get("LOCALAPPDATA", "")) / "hermes" / "tools",
        Path("C:/ffmpeg/bin"),
        Path("D:/tools/ffmpeg/bin"),
        Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32",
    ]
    for root in roots:
        try:
            for cand in sorted(root.rglob(f"{tool}.exe"), reverse=True):
                return str(cand)
        except OSError:
            continue
    raise ValueError(f'{tool} was not found: install ffmpeg or configure it in the config "video" section')


def _cache_dir(key: str) -> Path:
    d = _CACHE_ROOT / f"strata-video-{key}"
    d.mkdir(parents=True, exist_ok=True)
    return d


def _drop_stale_cache(keep: int = 24) -> None:
    try:
        dirs = sorted((p for p in _CACHE_ROOT.glob("strata-video-*") if p.is_dir()),
                      key=lambda p: p.stat().st_mtime, reverse=True)
        for p in dirs[keep:]:
            shutil.rmtree(p, ignore_errors=True)
    except OSError:
        pass


def probe(src: str, cfg: dict) -> tuple[float, int, int]:
    """-> (duration_s, width, height)."""
    out = subprocess.run(
        [find_tool(cfg["ffprobe"]), "-v", "error", "-select_streams", "v:0",
         "-show_entries", "stream=width,height:format=duration", "-of", "json", src],
        capture_output=True, text=True, timeout=cfg["timeout_s"],
    )
    if out.returncode != 0:
        raise ValueError(f"ffprobe could not read the video: {(out.stderr or out.stdout).strip()[:200]}")
    data = json.loads(out.stdout or "{}")
    stream = (data.get("streams") or [{}])[0]
    dur = float((data.get("format") or {}).get("duration") or stream.get("duration") or 0)
    w, h = int(stream.get("width") or 0), int(stream.get("height") or 0)
    if dur <= 0 or w <= 0 or h <= 0:
        raise ValueError("ffprobe reported no valid video stream")
    return dur, w, h


def tokens_per_frame(w: int, h: int, max_side: int) -> int:
    """Estimate Qwen-VL image token cost (14px patch x 2x merge = 28px stride)."""
    if w <= 0 or h <= 0:
        return 1196
    scale = min(1.0, max_side / max(w, h))
    sw, sh = max(1, int(w * scale)), max(1, int(h * scale))
    return -(-sw // 28) * -(-sh // 28)


def plan(duration: float, w: int, h: int, item: dict, cfg: dict) -> tuple[float, int, int]:
    """-> (effective_fps, n_frames, max_side) bounded by fps, max_video_tokens, and max_frames."""
    fps = float(item.get("fps") or cfg["fps"])
    budget = int(item.get("max_video_tokens") or cfg["max_video_tokens"])
    max_side = int(item.get("max_side") or cfg["max_side"])
    max_frames = int(item.get("max_frames") or cfg["max_frames"])
    per = tokens_per_frame(w, h, max_side)
    # Form-B native 3D pairs fuse 2 frames per temporal slice (temporal_patch_size=2) -> 2x frame capacity
    by_budget = max(2, 2 * (budget // per)) if cfg.get("native") else max(1, budget // per)
    by_fps = max(1, int(fps * duration))
    n = min(by_budget, by_fps, max_frames)
    return (n / duration if duration > 0 else fps), n, max_side


def _stamp(t: float) -> str:
    s = int(round(t))
    return f"t={s // 60:02d}:{s % 60:02d}"


def _video_source(item: dict) -> str | None:
    v = item.get("video") or item.get("video_url")
    if isinstance(v, dict):
        v = v.get("url")
    return v if isinstance(v, str) and v else None


def _download(url: str, cfg: dict) -> Path:
    suffix = Path(url.split("?")[0]).suffix or ".mp4"
    d = _cache_dir("download")
    dest = d / (hashlib.sha1(url.encode()).hexdigest()[:16] + suffix)
    if not dest.exists():
        tmp = dest.with_suffix(dest.suffix + ".part")
        with urllib.request.urlopen(url, timeout=cfg["timeout_s"]) as r, open(tmp, "wb") as f:
            while block := r.read(1 << 20):
                f.write(block)
        tmp.replace(dest)
    return dest


def frames(src: str, item: dict, vcfg: dict | None, log=None) -> tuple[list[str], dict]:
    """Extract & cache video frames as JPEGs; returns (paths, stats)."""
    cfg = _cfg(vcfg)
    local = str(_download(src, cfg)) if src.startswith(("http://", "https://")) else src
    path = Path(local)
    if not path.exists():
        raise ValueError(f"the video file does not exist: {local}")
    stat = path.stat()
    dur, w, h = probe(local, cfg)
    fps, n, max_side = plan(dur, w, h, item, cfg)
    key = hashlib.sha1(f"{local}|{stat.st_mtime_ns}|{stat.st_size}|{fps:.6f}|{n}|{max_side}".encode()).hexdigest()[:16]
    d = _cache_dir(key)
    existing = sorted(d.glob("frame*.jpg"))
    if len(existing) == n:
        paths = [str(p) for p in existing]
        fresh = False
    else:
        for p in existing:
            p.unlink(missing_ok=True)
        cmd = [
            find_tool(cfg["ffmpeg"]), "-hide_banner", "-loglevel", "error", "-i", local,
            "-vf", f"fps={fps:.6f},scale='min({max_side},iw)':-2", "-frames:v", str(n),
            "-q:v", "3", str(d / "frame%04d.jpg"),
        ]
        t0 = time.time()
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=cfg["timeout_s"])
        if out.returncode != 0:
            raise ValueError(f"ffmpeg could not read the video: {(out.stderr or '').strip()[:200]}")
        paths = [str(p) for p in sorted(d.glob("frame*.jpg"))]
        if not paths:
            raise ValueError("ffmpeg produced no frames")
        fresh = True
        if log:
            log(f"[strata] video: {len(paths)} frames from {dur:.0f}s in {time.time() - t0:.1f}s "
                f"({tokens_per_frame(w, h, max_side)} tokens/frame)")
    per = tokens_per_frame(w, h, max_side)
    stats = {
        "frames": len(paths),
        "duration_s": round(dur, 1),
        "fps": round(fps, 3),
        "tokens_per_frame": per,
        "video_tokens": len(paths) * per,
        "extracted": fresh,
    }
    return paths, stats


def native_parts(src: str, item: dict, vcfg: dict | None, log=None) -> tuple[list, dict]:
    """Form-B native 3D video: extract cached frames, write UTF-8 manifest, hand 'vidf:<manifest>' to strata-vision.
    Adjacent frame pairs fuse via v.patch_embd.weight + .1 into SVE2 with true 3D (t, h, w) M-RoPE positions."""
    paths, stats = frames(src, item, vcfg, log)
    manifest = Path(paths[0]).parent / "frames.txt"
    body = "\n".join(paths) + "\n"
    if not manifest.is_file() or manifest.read_text(encoding="utf-8") != body:
        manifest.write_text(body, encoding="utf-8")
    dur, n, fps, per = stats["duration_s"], len(paths), stats["fps"], stats["tokens_per_frame"]
    est = -(-n // 2) * per
    header = (f"[video: {dur:.0f} s, {n} frames at {fps:.2f} fps; temporal positions are carried by "
              f"3D M-RoPE (SVE2), t=0 s at the first frame]")
    parts = [
        {"type": "text", "text": header},
        {"type": "image", "source": f"vidf:{manifest}"},
    ]
    stats = {**stats, "video_tokens": est, "native": True, "manifest": str(manifest)}
    if log:
        log(f"[strata] video (native Form-B SVE2): {n} frames -> {-(-n // 2)} 3D temporal slices (~{est} tokens)")
    return parts, stats


def expand_video_parts(messages: list, vcfg: dict | None = None, log=None, native_ok: bool = True) -> tuple[list, list]:
    """Replace video parts with Form-B SVE2 (when native enabled & supported) or Form-A timestamped frames."""
    has_video = any(
        isinstance(m, dict) and isinstance(m.get("content"), list)
        and any(isinstance(i, dict) and _video_source(i) is not None for i in m["content"])
        for m in messages
    )
    if not has_video:
        return messages, []
    _drop_stale_cache()
    use_native = bool(_cfg(vcfg).get("native")) and bool(native_ok)
    all_stats, out_messages = [], []
    for m in messages:
        content = m.get("content") if isinstance(m, dict) else None
        if not isinstance(content, list) or not any(isinstance(i, dict) and _video_source(i) is not None for i in content):
            out_messages.append(m)
            continue
        parts = []
        for item in content:
            src = _video_source(item) if isinstance(item, dict) else None
            if src is None:
                parts.append(item)
                continue
            if use_native:
                vp, stats = native_parts(src, item, vcfg, log)
                parts.extend(vp)
                all_stats.append(stats)
                continue
            paths, stats = frames(src, item, vcfg, log)
            all_stats.append(stats)
            fps = stats["fps"] or 1.0
            for j, frame_path in enumerate(paths):
                parts.append({"type": "text", "text": _stamp(j / fps)})
                parts.append({"type": "image", "source": frame_path})
        out_messages.append({**m, "content": parts})
    return out_messages, all_stats
