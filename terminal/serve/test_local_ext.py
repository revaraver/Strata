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

    def test_auto_effort_and_models_capability_announcement(self):
        reg = profiles.ProfileRegistry()
        reg.set([
            {"name": "strata_compress", "thinking": "off"},
            {"name": "strata_vision", "thinking": "on", "reasoning_effort": "low", "reasoning_budget_tokens": 2048},
            {"name": "strata_4096", "thinking": "inherit", "reasoning_effort": "auto", "reasoning_budget_tokens": 4096},
            {"name": "strata_1", "thinking": "on", "reasoning_effort": "auto", "reasoning_budget_tokens": 1},
        ], base_model="qwen-base")

        # strata_4096 (inherit + auto): preserves client's effort (including none & high) and keeps budget 4096
        r_low = reg.apply_request_policy({"model": "strata_4096", "reasoning_effort": "low"}, "openai")
        self.assertEqual(r_low["reasoning_effort"], "low")
        r_none = reg.apply_request_policy({"model": "strata_4096", "reasoning_effort": "none"}, "openai")
        self.assertEqual(r_none["reasoning_effort"], "none")
        r_resp = reg.apply_request_policy({"model": "strata_4096", "reasoning": {"effort": "high"}}, "responses")
        self.assertEqual(r_resp["reasoning"]["effort"], "high")
        self.assertEqual(reg.budget_override({"model": "strata_4096"}), 4096)

        # strata_1 (on + auto): clears client none/off, preserves client low/high, keeps budget 1
        r1_off = reg.apply_request_policy({"model": "strata_1", "reasoning_effort": "none"}, "openai")
        self.assertNotIn("reasoning_effort", r1_off)
        r1_high = reg.apply_request_policy({"model": "strata_1", "reasoning_effort": "high"}, "openai")
        self.assertEqual(r1_high["reasoning_effort"], "high")
        self.assertEqual(reg.budget_override({"model": "strata_1"}), 1)

        # strata_vision (locked low): overrides client high
        rv = reg.apply_request_policy({"model": "strata_vision", "reasoning_effort": "high"}, "openai")
        self.assertEqual(rv["reasoning_effort"], "low")
        self.assertEqual(reg.budget_override({"model": "strata_vision"}), 2048)

        # /v1/models capability announcement per profile
        base_entry = {
            "id": "qwen-base",
            "context_length": 262144,
            "max_output_tokens": 262144,
            "modalities": {"input": ["text", "image"], "output": ["text"]},
            "supported_reasoning_levels": ["none", "low", "medium", "high"],
        }
        entries = {e["id"]: e for e in reg.model_entries(base_entry, "qwen-base")}
        self.assertNotIn("supported_reasoning_levels", entries["strata_compress"])
        self.assertNotIn("supported_reasoning_levels", entries["strata_vision"])
        self.assertEqual(entries["strata_4096"]["supported_reasoning_levels"], ["none", "low", "medium", "high"])
        self.assertEqual(entries["strata_1"]["supported_reasoning_levels"], ["low", "medium", "high"])
        self.assertEqual(entries["strata_4096"]["modalities"], {"input": ["text", "image"], "output": ["text"]})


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
        with tempfile.TemporaryDirectory() as td:
            f1, f2 = str(Path(td) / "f1.jpg"), str(Path(td) / "f2.jpg")
            fake_frames = ([f1, f2], {"frames": 2, "duration_s": 2.0, "fps": 1.0,
                                      "tokens_per_frame": 100, "video_tokens": 200, "extracted": True})
            with mock.patch.object(video, "frames", return_value=fake_frames):
                # Form A fallback (native_ok=False)
                expanded_a, stats_a = video.expand_video_parts(msgs, {}, native_ok=False)
                # Form B native 3D SVE2 (native_ok=True)
                expanded_b, stats_b = video.expand_video_parts(msgs, {}, native_ok=True)
            self.assertEqual(len(stats_a), 1)
            parts_a = expanded_a[0]["content"]
            self.assertEqual(parts_a[1], {"type": "text", "text": "t=00:00"})
            self.assertEqual(parts_a[2], {"type": "image", "source": f1})
            self.assertEqual(parts_a[3], {"type": "text", "text": "t=00:01"})
            self.assertEqual(parts_a[4], {"type": "image", "source": f2})
            self.assertTrue(stats_b[0]["native"])
            parts_b = expanded_b[0]["content"]
            self.assertEqual(parts_b[2]["type"], "image")
            self.assertTrue(parts_b[2]["source"].startswith("vidf:"))
            self.assertTrue(Path(parts_b[2]["source"][5:]).read_text(encoding="utf-8").splitlines() == [f1, f2])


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
                # GET /v1/models lists base + profile with auto-announced capabilities
                with urllib.request.urlopen(f"{base}/v1/models", timeout=2) as r:
                    models = json.loads(r.read())["data"]
                by_id = {m["id"]: m for m in models}
                self.assertIn("mock-base", by_id)
                self.assertIn("fast_no_think", by_id)
                self.assertEqual(by_id["mock-base"]["supported_reasoning_levels"], ["none", "low", "medium", "high"])
                self.assertEqual(by_id["mock-base"]["modalities"], {"input": ["text"], "output": ["text"]})
                self.assertEqual(by_id["mock-base"]["max_output_tokens"], by_id["mock-base"]["context_length"])
                self.assertNotIn("supported_reasoning_levels", by_id["fast_no_think"])

                # Family-aware reasoning levels (hy4 & inkling2)
                svc.set_family("hy4")
                with urllib.request.urlopen(f"{base}/v1/models", timeout=2) as r:
                    hy4_base = {m["id"]: m for m in json.loads(r.read())["data"]}["mock-base"]
                self.assertEqual(hy4_base["supported_reasoning_levels"], ["none", "high", "max"])
                svc.set_family("inkling2")
                with urllib.request.urlopen(f"{base}/v1/models", timeout=2) as r:
                    ink_base = {m["id"]: m for m in json.loads(r.read())["data"]}["mock-base"]
                self.assertNotIn("supported_reasoning_levels", ink_base)
                svc.set_family(None)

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
        v_keep = server.Vision({"exe": "x", "mmproj": "m", "model": "g", "gpu": True, "elastic": True, "elastic_idle_s": -1}, lazy=True)
        self.assertEqual(v_keep.elastic_idle_s, -1.0)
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

    def test_vision_idle_runtime_and_config_hot_switch(self):
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "strata-vis.json"
            cfg_path.write_text(json.dumps({
                "model_name": "mock-vis",
                "vision": {"exe": "x", "mmproj": "m", "model": "g", "gpu": True, "elastic": True, "elastic_idle_s": 0},
            }), encoding="utf-8")

            tok = server.ByteTokenizer()
            tpl = server.ChatTemplate(server.ROOT / "serve" / "chat_template.jinja")
            svc = server.Service(server.MockEngine(tok, ["ok"]), tok, tpl, model_name="mock-vis")
            svc.api_key = "secret-key"
            svc.config_path = str(cfg_path)

            class FakeVision:
                elastic = True
                elastic_mib = 2048
                elastic_idle_s = 0.0
                _alive = False
                unload_count = 0

                def alive(self):
                    return self._alive

                def unload(self):
                    self._alive = False
                    self.unload_count += 1

            svc.vision = FakeVision()
            httpd = server.serve(svc, host="127.0.0.1", port=0)
            port = httpd.server_address[1]
            try:
                base = f"http://127.0.0.1:{port}"
                hdr = {"Content-Type": "application/json", "Authorization": "Bearer secret-key"}
                # 1. Runtime hot-switch to 120s via POST /v1/vision/idle (does NOT alter config file's 0 default)
                req = urllib.request.Request(
                    f"{base}/v1/vision/idle",
                    data=json.dumps({"idle_s": 120}).encode(),
                    headers=hdr,
                )
                with urllib.request.urlopen(req, timeout=2) as r:
                    res = json.loads(r.read())
                self.assertEqual(res["elastic_idle_s"], 120.0)
                self.assertEqual(svc.vision.elastic_idle_s, 120.0)
                self.assertEqual(json.loads(cfg_path.read_text(encoding="utf-8"))["vision"]["elastic_idle_s"], 0)

                # 2. Metrics reflects updated runtime idle_s
                m_req = urllib.request.Request(f"{base}/metrics", headers={"Authorization": "Bearer secret-key"})
                with urllib.request.urlopen(m_req, timeout=2) as r:
                    m = json.loads(r.read())
                self.assertTrue(m["engine"]["vision_elastic"])
                self.assertEqual(m["engine"]["vision_elastic_idle_s"], 120.0)

                # 3. Switching back to 0 while encoder is alive unloads it immediately
                svc.vision._alive = True
                req2 = urllib.request.Request(
                    f"{base}/v1/vision/idle",
                    data=json.dumps({"idle_s": 0}).encode(),
                    headers=hdr,
                )
                with urllib.request.urlopen(req2, timeout=2) as r:
                    res2 = json.loads(r.read())
                self.assertEqual(res2["elastic_idle_s"], 0.0)
                self.assertTrue(res2["unloaded"])
                self.assertEqual(svc.vision.unload_count, 1)

                # 4. Persistent Settings change via POST /config also hot-applies
                req3 = urllib.request.Request(
                    f"{base}/config",
                    data=json.dumps({"set": {"vision.elastic_idle_s": 60}}).encode(),
                    headers=hdr,
                )
                with urllib.request.urlopen(req3, timeout=2) as r:
                    res3 = json.loads(r.read())
                self.assertIn("vision.elastic_idle_s", res3["hot"])
                self.assertEqual(svc.vision.elastic_idle_s, 60.0)
                self.assertEqual(json.loads(cfg_path.read_text(encoding="utf-8"))["vision"]["elastic_idle_s"], 60)
            finally:
                httpd.shutdown()
                httpd.server_close()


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

                # Regression: Responses API request with reasoning.effort=low must record "low"
                # even when /settings shared default has reasoning_effort="high"
                svc.shared = {"reasoning_effort": "high"}
                svc.set_model_profiles([
                    {"name": "p_off", "thinking": "off"},
                    {"name": "strata_4096", "thinking": "inherit", "reasoning_effort": "auto", "reasoning_budget_tokens": 4096},
                ])
                resp_req = urllib.request.Request(
                    f"{base}/v1/responses",
                    data=json.dumps({
                        "model": "strata_4096",
                        "input": "hi",
                        "reasoning": {"effort": "low"},
                        "stream": False,
                    }).encode(),
                    headers={"Content-Type": "application/json"},
                )
                with urllib.request.urlopen(resp_req, timeout=5) as r:
                    json.loads(r.read())
                with urllib.request.urlopen(f"{base}/metrics", timeout=2) as r:
                    reqs2 = json.loads(r.read())["requests"]
                h_low = next(x for x in reqs2 if x.get("model") == "strata_4096")
                self.assertEqual(h_low["thinking_effort"], "low")
                self.assertEqual(h_low["thinking_budget"], 4096)
            finally:
                httpd.shutdown()
                httpd.server_close()


class TestDeviceParkLifecycle(unittest.TestCase):
    def test_unload_parks_by_default_and_full_exits(self):
        tok = server.ByteTokenizer()
        tpl = server.ChatTemplate(server.ROOT / "serve" / "chat_template.jinja")
        eng = server.MockEngine(tok, ["hello"])
        eng.device_park_enabled = True
        eng.parked = False
        eng._alive = True
        eng.unloaded = False
        eng.info = {"vram_elastic": 1, "vram": {"elastic": True, "reserve_mib": 4096}}
        cmds = []

        def alive():
            return eng._alive

        def unload():
            eng._alive = False
            eng.unloaded = True
            eng.parked = False
            cmds.append(("EXIT", None))

        def device_command(command, reserve_mib=None, timeout=120.0):
            cmds.append((command, reserve_mib))
            if command == "PARK":
                eng.parked = True
                out = {"parked": 1, "host_bytes": 8 << 30, "vram_free_mib": 42000, "ms": 3800.0}
            else:
                eng.parked = False
                out = {"parked": 0, "host_bytes": 0, "vram_free_mib": 14000, "ms": 2500.0}
                eng.info["vram"] = {"reserve_mib": reserve_mib or 4096, "vram_free_mib": 14000, "expert_cache_mib": 25000}
            eng.info["device_park"] = out
            return out

        def vram(reserve_mib=None, timeout=120.0, device=None):
            cmds.append(("VRAM", reserve_mib))
            return {"reserve_mib": reserve_mib, "vram_free_mib": 14000, "expert_cache_mib": 25000}

        eng.alive = alive
        eng.unload = unload
        eng.device_command = device_command
        eng.vram = vram

        svc = server.Service(eng, tok, tpl, model_name="mock-park")
        httpd = server.serve(svc, host="127.0.0.1", port=0)
        port = httpd.server_address[1]
        try:
            base = f"http://127.0.0.1:{port}"
            req = urllib.request.Request(f"{base}/unload", data=b"{}", headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=2) as r:
                res = json.loads(r.read())
            self.assertEqual(res["status"], "unloaded")
            self.assertTrue(res["parked"])
            self.assertTrue(eng.alive())
            self.assertEqual(svc.metrics()["live"]["state"], "unloaded")
            self.assertTrue(svc.metrics()["engine"]["parked"])

            # /v1/vram wakes a parked engine in-place
            out = svc.vram(16384)
            self.assertEqual(out["status"], "ok")
            self.assertFalse(eng.parked)
            self.assertEqual(cmds, [("PARK", None), ("WAKE", 16384)])

            # /unload?full=1 exits the engine process
            req_f = urllib.request.Request(f"{base}/unload?full=1", data=b"{}", headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req_f, timeout=2) as r:
                res_f = json.loads(r.read())
            self.assertEqual(res_f["status"], "unloaded")
            self.assertFalse(res_f["parked"])
            self.assertFalse(eng.alive())
            self.assertEqual(cmds[-1], ("EXIT", None))
        finally:
            httpd.shutdown()
            httpd.server_close()


class TestFormBVideo(unittest.TestCase):
    def test_native_plan_doubles_frame_budget_and_builds_vidf_manifest(self):
        from serve.local_ext import video
        cfg_a = video._cfg({"native": False, "max_video_tokens": 2000, "fps": 10.0, "max_frames": 64, "max_side": 560})
        cfg_b = video._cfg({"native": True, "max_video_tokens": 2000, "fps": 10.0, "max_frames": 64, "max_side": 560})
        _, na, _ = video.plan(10.0, 560, 560, {}, cfg_a)
        _, nb, _ = video.plan(10.0, 560, 560, {}, cfg_b)
        self.assertEqual(nb, na * 2)


if __name__ == "__main__":
    unittest.main()
