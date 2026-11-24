"""Comprehensive unit tests for serve/local_ext (profiles, vram_panel, video, translation, monitor)."""
from __future__ import annotations

import base64
import json
import tempfile
import threading
import unittest
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

from serve import frontend, responses, runconfig, server
from serve.local_ext import profiles, reasoning_history, translation, translation_monitor, translation_text, video, vram_panel


class TestProfiles(unittest.TestCase):
    def test_shared_file_load_and_save_strips_inline(self):
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            shared = d / "shared-profiles.json"
            shared.write_text(json.dumps([{"name": "p_off", "thinking": "off"}]), encoding="utf-8")
            cfg_path = d / "strata-test.json"
            cfg_path.write_text(json.dumps({
                "model_name": "base-model",
                "model_profiles_file": str(shared),
            }), encoding="utf-8")

            loaded = runconfig.load(cfg_path)
            self.assertEqual(loaded["model_profiles"], [{"name": "p_off", "thinking": "off"}])

            new_cfg, changed = runconfig.apply(loaded, {
                "model_profiles": [
                    {"name": "p_off", "thinking": "off"},
                    {"name": "p_cap", "thinking": "on", "reasoning_effort": "low", "reasoning_budget_tokens": 512},
                ]
            })
            self.assertEqual(changed, ["model_profiles"])
            runconfig.save(cfg_path, new_cfg)

            raw_model = json.loads(cfg_path.read_text(encoding="utf-8"))
            self.assertNotIn("model_profiles", raw_model)
            self.assertEqual(raw_model["model_profiles_file"], str(shared))
            raw_shared = json.loads(shared.read_text(encoding="utf-8"))
            self.assertEqual(len(raw_shared), 2)
            self.assertEqual(raw_shared[1]["reasoning_budget_tokens"], 512)

    def test_policy_overrides_across_apis(self):
        reg = profiles.ProfileRegistry()
        reg.set([
            {"name": "p_off", "thinking": "off"},
            {"name": "p_on", "thinking": "on"},
            {"name": "p_med", "thinking": "on", "reasoning_effort": "medium", "reasoning_budget_tokens": 100},
        ], base_model="base", aliases=["alias1"])

        # OpenAI: thinking=off beats client high
        r1 = reg.apply_request_policy({"model": "p_off", "reasoning_effort": "high",
                                       "chat_template_kwargs": {"enable_thinking": True}}, "openai")
        self.assertEqual(r1["reasoning_effort"], "none")
        self.assertNotIn("chat_template_kwargs", r1)

        # OpenAI: thinking=on clears client's explicit off
        r2 = reg.apply_request_policy({"model": "p_on", "reasoning_effort": "none",
                                       "chat_template_kwargs": {"enable_thinking": False}}, "openai")
        self.assertNotIn("reasoning_effort", r2)
        self.assertNotIn("chat_template_kwargs", r2)

        # Anthropic: thinking=off sets disabled
        r3 = reg.apply_request_policy({"model": "p_off", "output_config": {"effort": "high"}}, "anthropic")
        self.assertEqual(r3["thinking"], {"type": "disabled"})
        self.assertNotIn("output_config", r3)

        # Responses: effort override
        r4 = reg.apply_request_policy({"model": "p_med"}, "responses")
        self.assertEqual(r4["reasoning"]["effort"], "medium")
        self.assertEqual(reg.budget_override({"model": "p_med"}), 100)


class TestVramPanel(unittest.TestCase):
    def test_presets_store_roundtrip_and_validation(self):
        with tempfile.TemporaryDirectory() as td:
            store = vram_panel.VramPresetsStore(Path(td) / "vram_presets.json")
            self.assertEqual(store.read()["unit"], "occupy")
            saved = store.write({"fast": 46000, "mid": 24000, "zero": 16000, "unit": "occupy"})
            self.assertEqual(saved["fast"], 46000)
            self.assertEqual(store.read()["zero"], 16000)
            with self.assertRaises(ValueError):
                store.write({"fast": -1})

    def test_enrich_metrics_adds_reserve_mib(self):
        class FakeSvc:
            engine = None
            def _engine_reserve(self):
                return 4096

        out = vram_panel.enrich_metrics(FakeSvc(), {"vram_elastic": 1})
        self.assertEqual(out["vram"]["reserve_mib"], 4096)
        self.assertTrue(out["vram"]["elastic"])


class TestVideoFormA(unittest.TestCase):
    def test_plan_and_frontend_video_parts(self):
        cfg = video._cfg({"fps": 2.0, "max_frames": 8, "max_video_tokens": 32768, "max_side": 1280})
        fps, n, max_side = video.plan(20.0, 1280, 720, {"max_frames": 5, "max_side": 640}, cfg)
        self.assertEqual(n, 5)
        self.assertEqual(max_side, 640)
        self.assertAlmostEqual(fps, 0.25)

        req = {"messages": [{"role": "user", "content": [
            {"type": "text", "text": "describe"},
            {"type": "video", "video": "clip.mp4", "fps": 1, "max_frames": 4},
        ]}]}
        msgs, _, _ = frontend.openai_to_messages(req)
        self.assertEqual(msgs[0]["content"][1]["type"], "video")
        self.assertEqual(msgs[0]["content"][1]["max_frames"], 4)

    def test_expand_video_parts_mocked(self):
        msgs = [{"role": "user", "content": [
            {"type": "text", "text": "hi"},
            {"type": "video_url", "video_url": {"url": "dummy.mp4"}, "fps": 1.0},
        ]}]
        fake_frames = (["/tmp/f1.jpg", "/tmp/f2.jpg"], {"frames": 2, "duration_s": 2.0, "fps": 1.0,
                                                       "tokens_per_frame": 100, "video_tokens": 200, "extracted": True})
        with mock.patch.object(video, "frames", return_value=fake_frames):
            expanded, stats = video.expand_video_parts(msgs, {})
        self.assertEqual(len(stats), 1)
        parts = expanded[0]["content"]
        self.assertEqual(parts[1], {"type": "text", "text": "t=00:00"})
        self.assertEqual(parts[2], {"type": "image", "source": "/tmp/f1.jpg"})
        self.assertEqual(parts[3], {"type": "text", "text": "t=00:01"})
        self.assertEqual(parts[4], {"type": "image", "source": "/tmp/f2.jpg"})


class TestTranslationAndMonitor(unittest.TestCase):
    def test_protected_spans_and_history_roundtrip(self):
        pt = translation_text.protect_text("Check `serve/server.py` and run `pytest`.")
        self.assertIn("ABC0", pt.masked)
        self.assertEqual(pt.restore("检查 ABC0 并运行 ABC1。"), "检查 `serve/server.py` 并运行 `pytest`。")

        # Regression: sentence boundary with protected spans (match.start() vs match.start)
        seg, rest = translation.take_segment("Check L1/L2 cache and alignas(64). Next sentence.", {"sentence_mode": True}, 0.0)
        self.assertEqual(seg, "Check L1/L2 cache and alignas(64).")
        self.assertEqual(rest, " Next sentence.")

        with tempfile.TemporaryDirectory() as td:
            hist = reasoning_history.ReasoningHistory(Path(td) / "hist.sqlite")
            hist.remember("Let us check the file.", "让我们检查这个文件。")
            restored = hist.messages([{"role": "assistant", "reasoning_content": "让我们检查这个文件。"}])
            self.assertEqual(restored[0]["reasoning_content"], "Let us check the file.")
            self.assertEqual(len(hist.recent(10)), 1)
            hist.close()

    def test_translation_wrap_and_responses_encrypted_content(self):
        # Start a tiny fake NMT server
        class FakeNmt(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass
            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b'{"status":"ok"}')
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                for idx, _ in enumerate(body["texts"]):
                    self.wfile.write(f'data: {json.dumps({"index": idx, "content": "中文思考。", "stop": False}, ensure_ascii=False)}\n\n'.encode())
                    self.wfile.write(f'data: {json.dumps({"index": idx, "content": "", "stop": True})}\n\n'.encode())

        httpd = ThreadingHTTPServer(("127.0.0.1", 0), FakeNmt)
        port = httpd.server_address[1]
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as td:
                cfg_path = Path(td) / "rt.json"
                cfg_path.write_text(json.dumps({"enabled": True, "auto_start": False, "port": port}), encoding="utf-8")
                mgr = translation.TranslationManager(cfg_path)
                try:
                    cancel = threading.Event()
                    src = iter([
                        ("event", frontend.Event("reasoning", "We need to check the config. ")),
                        ("event", frontend.Event("content", "Done.")),
                        ("done", {"finish": "stop", "completion_tokens": 5}),
                    ])
                    out = list(mgr.wrap(src, cancel))
                    rs = [ev for k, ev in out if k == "event" and ev.kind == "reasoning"]
                    self.assertGreaterEqual(len(rs), 1)
                    self.assertIn("中文思考。", "".join(e.text for e in rs))
                    self.assertEqual("".join(e.original_text or "" for e in rs), "We need to check the config. ")

                    # Responses Assembler preserves untranslated English inside encrypted_content
                    asm = responses.Assembler({"model": "test"}, "test", 10, {}, encrypted=True)
                    asm.start()
                    for ev in rs:
                        asm.feed(ev)
                    closed = asm.close()
                    item = closed[-1]["item"]
                    enc = item["encrypted_content"][len(responses.ENCRYPTED_PREFIX):]
                    payload = json.loads(base64.b64decode(enc).decode("utf-8"))
                    self.assertEqual(payload["text"], "We need to check the config. ")
                    self.assertEqual(payload["display_text"], "".join(e.text for e in rs))

                    # Monitor server responds with /status.json and /
                    class FakeSvc:
                        status_lock = threading.Lock()
                        status = {"busy": False}
                        live_reqs = {}
                    mon = translation_monitor.TranslationMonitorServer(FakeSvc(), mgr, port=0)
                    mon.start()
                    mon_port = mon._httpd.server_address[1]
                    try:
                        with urllib.request.urlopen(f"http://127.0.0.1:{mon_port}/status.json?n=10", timeout=2) as r:
                            snap = json.loads(r.read())
                        self.assertTrue(snap["ok"])
                        self.assertTrue(snap["health"]["alive"])
                        self.assertEqual(len(snap["segments"]), 1)
                        with urllib.request.urlopen(f"http://127.0.0.1:{mon_port}/", timeout=2) as r:
                            html = r.read().decode("utf-8")
                        self.assertIn("Strata 推理翻译监视器", html)
                    finally:
                        mon.close()
                finally:
                    mgr.close()
        finally:
            httpd.shutdown()
            httpd.server_close()


class TestLiveMockServerIntegration(unittest.TestCase):
    def test_vram_presets_models_and_config_hot_apply(self):
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            shared = d / "shared-profiles.json"
            shared.write_text(json.dumps([{"name": "fast_no_think", "thinking": "off"}]), encoding="utf-8")
            cfg_path = d / "strata-mock.json"
            cfg_path.write_text(json.dumps({
                "model_name": "mock-base",
                "model_profiles_file": str(shared),
            }), encoding="utf-8")

            tok = server.ByteTokenizer()
            tpl = server.ChatTemplate(server.ROOT / "serve" / "chat_template.jinja")
            svc = server.Service(server.MockEngine(tok, ["hello"]), tok, tpl, model_name="mock-base")
            svc.config_path = str(cfg_path)
            svc.vram_presets = vram_panel.VramPresetsStore(d / "vram_presets.json")
            svc.set_model_profiles(runconfig.load(cfg_path).get("model_profiles"))

            httpd = server.serve(svc, host="127.0.0.1", port=0)
            port = httpd.server_address[1]
            try:
                base = f"http://127.0.0.1:{port}"
                # GET /v1/models lists base + profile
                with urllib.request.urlopen(f"{base}/v1/models", timeout=2) as r:
                    models = json.loads(r.read())["data"]
                ids = [m["id"] for m in models]
                self.assertIn("mock-base", ids)
                self.assertIn("fast_no_think", ids)

                # POST + GET /v1/vram_presets
                req = urllib.request.Request(
                    f"{base}/v1/vram_presets",
                    data=json.dumps({"fast": 45000, "mid": 24000, "zero": 16000, "unit": "occupy"}).encode(),
                    headers={"Content-Type": "application/json"},
                )
                with urllib.request.urlopen(req, timeout=2) as r:
                    res = json.loads(r.read())
                self.assertEqual(res["fast"], 45000)

                # POST /config hot-applies a new profile and writes shared-profiles.json
                req2 = urllib.request.Request(
                    f"{base}/config",
                    data=json.dumps({"set": {"model_profiles": [
                        {"name": "fast_no_think", "thinking": "off"},
                        {"name": "deep_cap", "thinking": "on", "reasoning_budget_tokens": 2048},
                    ]}}).encode(),
                    headers={"Content-Type": "application/json"},
                )
                with urllib.request.urlopen(req2, timeout=2) as r:
                    c_res = json.loads(r.read())
                self.assertIn("model_profiles", c_res["hot"])
                self.assertIn("deep_cap", svc.profiles)
                self.assertEqual(len(json.loads(shared.read_text(encoding="utf-8"))), 2)
            finally:
                httpd.shutdown()
                httpd.server_close()


class TestElasticVisionUnload(unittest.TestCase):
    def test_elastic_idle_zero_parses_and_unloads_immediately(self):
        v_zero = server.Vision({"exe": "x", "mmproj": "m", "model": "g", "gpu": True, "elastic": True, "elastic_idle_s": 0}, lazy=True)
        self.assertEqual(v_zero.elastic_idle_s, 0.0)
        v_def = server.Vision({"exe": "x", "mmproj": "m", "model": "g", "gpu": True, "elastic": True}, lazy=True)
        self.assertEqual(v_def.elastic_idle_s, 120.0)

        tok = server.ByteTokenizer()
        tpl = server.ChatTemplate(server.ROOT / "serve" / "chat_template.jinja")
        eng = server.MockEngine(tok, ["ok"])
        vram_calls = []
        eng.vram = lambda mib: (vram_calls.append(mib) or {"expert_cache_mib": 20000, "expert_cache_full_mib": 30000})
        svc = server.Service(eng, tok, tpl, model_name="mock-base")

        class FakeVision:
            elastic = True
            elastic_mib = 2048
            elastic_idle_s = 0.0
            _alive = True
            unload_count = 0

            def alive(self):
                return self._alive

            def unload(self):
                self._alive = False
                self.unload_count += 1

        svc.vision = FakeVision()
        svc.vision_held = True
        res = svc._vision_down_unlocked("right after encoding")
        self.assertEqual(res, "down")
        self.assertEqual(svc.vision.unload_count, 1)
        self.assertFalse(svc.vision_held)
        self.assertEqual(vram_calls, [0])


class TestThinkingHotApplyAndHistoryMeta(unittest.TestCase):
    def test_config_hot_applies_thinking_and_records_history_meta(self):
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "strata-mock.json"
            cfg_path.write_text(json.dumps({"model_name": "mock-base"}), encoding="utf-8")
            tok = server.ByteTokenizer()
            tpl = server.ChatTemplate(server.ROOT / "serve" / "chat_template.jinja")
            svc = server.Service(server.MockEngine(tok, ["ok"]), tok, tpl, model_name="mock-base")
            svc.config_path = str(cfg_path)
            svc.set_model_profiles([{"name": "p_off", "thinking": "off"}])

            httpd = server.serve(svc, host="127.0.0.1", port=0)
            port = httpd.server_address[1]
            try:
                base = f"http://127.0.0.1:{port}"
                req = urllib.request.Request(
                    f"{base}/config",
                    data=json.dumps({"set": {"reasoning_effort": "low", "reasoning_budget_tokens": 512}}).encode(),
                    headers={"Content-Type": "application/json"},
                )
                with urllib.request.urlopen(req, timeout=2) as r:
                    res = json.loads(r.read())
                self.assertIn("reasoning_effort", res["hot"])
                self.assertIn("reasoning_budget_tokens", res["hot"])
                self.assertEqual(svc.config_effort, "low")
                self.assertEqual(svc.reasoning_budget({}), 512)

                svc.set_shared({"reasoning_budget_tokens": 128})
                self.assertEqual(svc.reasoning_budget({}), 128)
                self.assertEqual(svc.reasoning_budget({"reasoning_budget_tokens": 64}), 64)

                req2 = urllib.request.Request(
                    f"{base}/v1/chat/completions",
                    data=json.dumps({"model": "p_off", "messages": [{"role": "user", "content": "hi"}], "max_tokens": 16}).encode(),
                    headers={"Content-Type": "application/json"},
                )
                with urllib.request.urlopen(req2, timeout=5) as r:
                    json.loads(r.read())
                self.assertTrue(len(svc.history) >= 1)
                last = svc.history[-1]
                self.assertEqual(last["model"], "p_off")
                self.assertEqual(last["thinking_effort"], "none")
                self.assertEqual(last["reasoning_tokens"], 0)
            finally:
                httpd.shutdown()
                httpd.server_close()


if __name__ == "__main__":
    unittest.main()
