/* [local_ext] Modular Web UI extensions: VRAM mode card (synced with revar_monitor) & Model Profiles editor */
(() => {
  "use strict";

  const LS = {
    get(key, fallback) {
      try {
        const raw = localStorage.getItem("strata.ext." + key);
        return raw == null ? fallback : JSON.parse(raw);
      } catch {
        return fallback;
      }
    },
    set(key, val) {
      try { localStorage.setItem("strata.ext." + key, JSON.stringify(val)); } catch {}
    },
  };

  function authHeaders(json = false) {
    const h = {};
    if (json) h["Content-Type"] = "application/json";
    try {
      let k = "";
      const inp = document.getElementById("api-key");
      if (inp && typeof inp.value === "string") k = inp.value.trim();
      if (!k) {
        const raw = localStorage.getItem("strata.apikey");
        if (raw) {
          try { k = String(JSON.parse(raw) || "").trim(); } catch { k = raw.trim(); }
        }
      }
      if (!k) k = sessionStorage.getItem("strata.key") || localStorage.getItem("strata.key") || "";
      if (k) h["Authorization"] = "Bearer " + k;
    } catch {}
    return h;
  }

  function escHtml(s) {
    return String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  }

  function fmtNum(v, d = 0) {
    return v == null || !Number.isFinite(Number(v)) ? "--" : Number(v).toLocaleString(undefined, { maximumFractionDigits: d, minimumFractionDigits: d });
  }

  function notify(kind, title, detail) {
    if (typeof window.toast === "function") {
      window.toast(kind, title, detail || "", 4500);
    } else {
      console.log(`[strata-ext] ${kind}: ${title} ${detail || ""}`);
    }
  }

  // ------------------------------------------------------------------ 1. Model Profiles ("分身模型") Editor
  function profileRowHtml(p) {
    const name = escHtml(p?.name || "");
    const thinking = p?.thinking || "inherit";
    const effort = p?.reasoning_effort || "auto";
    const budget = p?.reasoning_budget_tokens ?? "";
    const opt = (val, cur, label) => `<option value="${val}"${cur === val ? " selected" : ""}>${label}</option>`;
    return `<div class="ext-profile-row" data-prof-row>
      <input class="st-input" data-pf="name" type="text" value="${name}" placeholder="例如 strata_4096">
      <select class="st-input" data-pf="thinking">
        ${opt("inherit", thinking, "跟随外部")}
        ${opt("off", thinking, "强制关闭")}
        ${opt("on", thinking, "强制开启")}
      </select>
      <select class="st-input" data-pf="effort">
        ${opt("auto", effort, "自动(听客户端)")}
        ${opt("none", effort, "锁定: none")}
        ${opt("low", effort, "锁定: low")}
        ${opt("medium", effort, "锁定: medium")}
        ${opt("high", effort, "锁定: high")}
      </select>
      <input class="st-input" data-pf="budget" type="number" min="0" step="1" value="${escHtml(budget)}" placeholder="预算 tokens">
      <button class="st-btn st-btn--secondary" type="button" data-pf-del>删除</button>
    </div>`;
  }

  function renderProfilesField(k, id) {
    const list = Array.isArray(k.value) ? k.value : [];
    const rows = list.map(profileRowHtml).join("");
    return `<div class="ext-profiles" id="${id}" data-ext-profiles>
      <div class="ext-profile-row ext-profile-head">
        <span>分身名称</span><span>思考开关</span><span>思考强度</span><span>思考预算</span><span></span>
      </div>
      <div data-pf-list>${rows}</div>
      <div class="ext-profile-actions">
        <button class="st-btn st-btn--secondary" type="button" data-pf-add>+ 新增分身模型</button>
        <span class="muted small">强度选「自动」时听外部客户端控制并自动通告给 Magpie；选具体档位则由服务端锁定</span>
      </div>
    </div>`;
  }

  function readProfilesField(_k, el) {
    const rows = [...el.querySelectorAll("[data-prof-row]")];
    const out = [];
    for (const row of rows) {
      const name = row.querySelector('[data-pf="name"]').value.trim();
      if (!name) continue;
      const thinking = row.querySelector('[data-pf="thinking"]').value || "inherit";
      const item = { name, thinking };
      const effort = row.querySelector('[data-pf="effort"]').value || "auto";
      if (thinking !== "off" && effort) item.reasoning_effort = effort;
      const bStr = row.querySelector('[data-pf="budget"]').value.trim();
      if (bStr !== "") item.reasoning_budget_tokens = Number(bStr);
      out.push(item);
    }
    return out.length ? out : null;
  }

  document.addEventListener("click", (e) => {
    const addBtn = e.target.closest("[data-pf-add]");
    if (addBtn) {
      const box = addBtn.closest("[data-ext-profiles]");
      box.querySelector("[data-pf-list]").insertAdjacentHTML("beforeend", profileRowHtml({}));
      return;
    }
    const delBtn = e.target.closest("[data-pf-del]");
    if (delBtn) {
      delBtn.closest("[data-prof-row]").remove();
    }
  });

  // ------------------------------------------------------------------ 2. VRAM Mode Floating Card (revar_monitor sync)
  const VF = {
    fast: LS.get("vram_fast_occupy", 47044),
    mid: LS.get("vram_mid_occupy", 24140),
    zero: LS.get("vram_zero_occupy", 16372),
    total: null,
    busy: false,
    el: null,
  };

  function toReserve(occupy) {
    return Math.max(0, (VF.total != null ? VF.total : 49152) - occupy);
  }

  function syncPresetsToServer() {
    fetch("v1/vram_presets", {
      method: "POST",
      headers: authHeaders(true),
      body: JSON.stringify({ fast: VF.fast, mid: VF.mid, zero: VF.zero, unit: "occupy" }),
    }).catch(() => {});
  }

  function loadPresetsFromServer() {
    fetch("v1/vram_presets", { headers: authHeaders() })
      .then((r) => (r.ok ? r.json() : {}))
      .then((j) => {
        if (j.unit !== "occupy") return;
        if (typeof j.fast === "number") { VF.fast = j.fast; LS.set("vram_fast_occupy", VF.fast); }
        if (typeof j.mid === "number") { VF.mid = j.mid; LS.set("vram_mid_occupy", VF.mid); }
        if (typeof j.zero === "number") { VF.zero = j.zero; LS.set("vram_zero_occupy", VF.zero); }
        refreshPresetInputs();
      })
      .catch(() => {});
  }

  function refreshPresetInputs() {
    if (!VF.el) return;
    VF.el.querySelector("#vf-fast-mib").value = VF.fast;
    VF.el.querySelector("#vf-mid-mib").value = VF.mid;
    VF.el.querySelector("#vf-zero-mib").value = VF.zero;
  }

  async function postVramAction(path, body) {
    if (VF.busy || !VF.el) return;
    VF.busy = true;
    VF.el.querySelectorAll("button").forEach((b) => { b.disabled = true; });
    try {
      const r = await fetch(path, { method: "POST", headers: authHeaders(true), body: JSON.stringify(body || {}) });
      const j = await r.json().catch(() => ({}));
      if (!r.ok) {
        notify("error", "操作失败", (j.error && j.error.message) || `HTTP ${r.status}`);
      } else if (j.status === "busy") {
        notify("warn", "模型正忙", "请等待当前生成完成后再切换显存档位。");
      } else if (j.status === "ok") {
        notify("success", "显存已调整", j.vram_free_mib != null ? `当前空闲 ${fmtNum(j.vram_free_mib / 1024, 1)} GB` : "");
      } else if (path.startsWith("unload")) {
        if (j.parked) {
          notify("success", "显存已休眠 (保KV)", "进程与对话 KV 已留在锁页内存，下次请求 2–4 秒恢复。");
        } else {
          notify("success", "模型已完全卸载", "引擎进程已退出并释放全部显存，下次请求冷启动重载。");
        }
      } else {
        notify("info", "显存指令已提交", j.note || j.status || "");
      }
    } catch (err) {
      notify("error", "无法连接服务", String(err));
    } finally {
      VF.busy = false;
      VF.el.querySelectorAll("button").forEach((b) => { b.disabled = false; });
    }
  }

  function ensureVramCard() {
    if (VF.el) return VF.el;
    const card = document.createElement("aside");
    card.id = "vram-float";
    card.className = "st-card vram-float";
    card.hidden = true;
    card.innerHTML = `
      <div class="vf-head">
        <span class="card-title">显存模式</span>
        <span class="vf-head-right">
          <span class="muted small" id="vf-mode">默认</span>
          <button class="st-btn st-btn--secondary vf-collapse" id="vf-collapse" type="button" title="收起/展开显存面板">−</button>
        </span>
      </div>
      <div class="vf-body">
        <div class="vf-btns">
          <button class="st-btn st-btn--secondary" id="vf-fast" type="button">高 (满速)</button>
          <button class="st-btn st-btn--secondary" id="vf-mid" type="button">中 (均衡)</button>
          <button class="st-btn st-btn--secondary" id="vf-zero" type="button">低 (让出Comfy)</button>
          <button class="st-btn st-btn--secondary" id="vf-unload" type="button" title="显存休眠：释放显存但保留进程与 KV，2-4 秒秒醒">卸载 (休眠)</button>
          <button class="st-btn st-btn--secondary vf-full-btn" id="vf-unload-full" type="button" title="退出引擎进程并释放全部显存与锁页内存">完全卸载 (退出进程)</button>
        </div>
        <div class="vf-set">
          <label for="vf-fast-mib">高占用 MiB</label><input class="st-input" id="vf-fast-mib" type="number" min="0" step="256">
          <label for="vf-mid-mib">中占用 MiB</label><input class="st-input" id="vf-mid-mib" type="number" min="0" step="256">
          <label for="vf-zero-mib">低占用 MiB</label><input class="st-input" id="vf-zero-mib" type="number" min="0" step="256">
        </div>
        <div class="vf-vision-row" id="vf-vision-row" hidden>
          <span class="muted small">视觉热切换</span>
          <div class="vf-vision-btns">
            <button class="st-btn st-btn--secondary" id="vf-vis-0" type="button" title="每次编码完立刻卸载视觉模型，最省显存">用完即卸</button>
            <button class="st-btn st-btn--secondary" id="vf-vis-120" type="button" title="120 秒空闲后自动卸载，适合连发多图">常驻 120s</button>
            <button class="st-btn st-btn--secondary" id="vf-vis-keep" type="button" title="立刻加载并常驻显存，仅在点“卸载(休眠)”或“完全卸载”时释放">常驻不卸</button>
          </div>
        </div>
        <div class="vf-vision-row" id="vf-cvec-row" hidden>
          <span class="muted small">去拒绝破解 (cvec)</span>
          <div class="vf-vision-btns">
            <button class="st-btn st-btn--secondary" id="vf-cvec-on" type="button" title="全局热开启正交投影去拒绝（网页 + Magpie 立即生效，重启恢复启动配置默认）">开启</button>
            <button class="st-btn st-btn--secondary" id="vf-cvec-off" type="button" title="全局热关闭正交投影（恢复 100% 原版无损模型，重启恢复启动配置默认）">关闭</button>
          </div>
        </div>
        <div class="vf-facts" id="vf-facts"></div>
        <div class="vf-note" id="vf-note"></div>
        <a class="vf-link" id="vf-rt-link" href="http://127.0.0.1:8097/" target="_blank" rel="noopener noreferrer" hidden>打开推理翻译监视面板 ↗</a>
      </div>
    `;
    document.body.appendChild(card);
    VF.el = card;
    const applyCollapsed = (c) => {
      card.classList.toggle("is-collapsed", !!c);
      document.body.classList.toggle("vf-open", !c && !card.hidden);
      const b = card.querySelector("#vf-collapse");
      if (b) b.textContent = c ? "+" : "−";
    };
    applyCollapsed(LS.get("vram_collapsed", false));
    card.querySelector("#vf-collapse").onclick = () => {
      const next = !card.classList.contains("is-collapsed");
      LS.set("vram_collapsed", next);
      applyCollapsed(next);
    };
    refreshPresetInputs();

    const bindInput = (sel, key) => {
      const inp = card.querySelector(sel);
      inp.onchange = () => {
        VF[key] = Math.max(0, parseInt(inp.value || "0", 10));
        inp.value = VF[key];
        LS.set(`vram_${key}_occupy`, VF[key]);
        syncPresetsToServer();
      };
    };
    bindInput("#vf-fast-mib", "fast");
    bindInput("#vf-mid-mib", "mid");
    bindInput("#vf-zero-mib", "zero");

    card.querySelector("#vf-fast").onclick = () => postVramAction("v1/vram", { reserve_mib: toReserve(VF.fast) });
    card.querySelector("#vf-mid").onclick = () => postVramAction("v1/vram", { reserve_mib: toReserve(VF.mid) });
    card.querySelector("#vf-zero").onclick = () => postVramAction("v1/vram", { reserve_mib: toReserve(VF.zero) });
    card.querySelector("#vf-unload").onclick = () => postVramAction("unload", {});
    card.querySelector("#vf-unload-full").onclick = () => postVramAction("unload?full=1", {});
    const setVisionIdle = async (sec) => {
      const btns = card.querySelectorAll("#vf-vision-row button");
      btns.forEach((b) => { b.disabled = true; });
      try {
        const r = await fetch("v1/vision/idle", { method: "POST", headers: authHeaders(true), body: JSON.stringify({ idle_s: sec }) });
        const j = await r.json().catch(() => ({}));
        if (!r.ok) {
          notify("error", "视觉策略切换失败", (j.error && j.error.message) || `HTTP ${r.status}`);
        } else if (sec < 0) {
          notify("success", "视觉：常驻不卸",
            j.loaded_now ? "已立刻加载到显存并常驻（点击休眠/卸载时同步释放）。"
              : (j.loading_bg ? "当前请求结束后将在后台自动加载并常驻。"
                : (j.alive ? "当前已在显存常驻，不再自动卸载。" : "已切为常驻不卸（模型唤醒或发图后保持常驻）。")));
        } else {
          notify("success", sec === 0 ? "视觉：用完即卸 (0s)" : `视觉：连发常驻 (${sec}s)`,
            j.unloaded ? "已立即卸载当前空闲视觉模型。" : "已热生效（不覆盖启动默认配置）。");
        }
      } catch (err) {
        notify("error", "无法连接服务", String(err));
      } finally {
        btns.forEach((b) => { b.disabled = false; });
      }
    };
    card.querySelector("#vf-vis-0").onclick = () => setVisionIdle(0);
    card.querySelector("#vf-vis-120").onclick = () => setVisionIdle(120);
    card.querySelector("#vf-vis-keep").onclick = () => setVisionIdle(-1);
    card.querySelector("#vf-cvec-on").onclick = () => setCvecEnabled(true);
    card.querySelector("#vf-cvec-off").onclick = () => setCvecEnabled(false);
    loadPresetsFromServer();
    return card;
  }

  let cvecState = { loaded: false, enabled: false, busy: false };

  async function setCvecEnabled(enabled) {
    if (cvecState.busy) return;
    cvecState.busy = true;
    try {
      const r = await fetch("v1/cvec", {
        method: "POST",
        headers: authHeaders(true),
        body: JSON.stringify({ enabled: !!enabled }),
      });
      const j = await r.json().catch(() => ({}));
      if (!r.ok) {
        notify("error", "破解开关切换失败", (j.error && j.error.message) || `HTTP ${r.status}`);
      } else {
        cvecState.loaded = true;
        cvecState.enabled = !!j.enabled;
        syncCvecUi();
        notify("success",
          cvecState.enabled ? "去拒绝破解 (cvec)：已开启" : "去拒绝破解 (cvec)：已关闭 (原版)",
          "网页聊天与 Magpie/外部客户端立即热生效（重启恢复当前配置文件默认值）。");
      }
    } catch (err) {
      notify("error", "无法连接服务", String(err));
    } finally {
      cvecState.busy = false;
    }
  }

  function ensureCvecHeaderBtn() {
    let btn = document.getElementById("ext-cvec-pill");
    if (btn) return btn;
    const pill = document.getElementById("pill");
    if (!pill || !pill.parentNode) return null;
    btn = document.createElement("button");
    btn.id = "ext-cvec-pill";
    btn.type = "button";
    btn.className = "st-btn st-btn--secondary ext-cvec-pill";
    btn.hidden = true;
    btn.onclick = () => setCvecEnabled(!cvecState.enabled);
    pill.parentNode.insertBefore(btn, pill);
    return btn;
  }

  function syncCvecUi() {
    const btn = ensureCvecHeaderBtn();
    if (btn) {
      btn.hidden = !cvecState.loaded;
      if (cvecState.loaded) {
        btn.dataset.on = cvecState.enabled ? "1" : "0";
        btn.textContent = cvecState.enabled ? "破解(cvec): 开" : "破解(cvec): 关";
        btn.title = cvecState.enabled
          ? "当前已开启正交投影去拒绝（点击一键关闭恢复原版；对网页与所有 API 客户端热生效）"
          : "当前为原版无损模式（点击一键开启 214KB 正交投影去拒绝；对网页与所有 API 客户端热生效）";
      }
    }
    if (VF.el) {
      const cvecRow = VF.el.querySelector("#vf-cvec-row");
      if (cvecRow) {
        cvecRow.hidden = !cvecState.loaded;
        const bOn = VF.el.querySelector("#vf-cvec-on");
        const bOff = VF.el.querySelector("#vf-cvec-off");
        if (bOn) bOn.dataset.on = cvecState.enabled ? "1" : "0";
        if (bOff) bOff.dataset.on = !cvecState.enabled ? "1" : "0";
      }
    }
  }

  function renderVramCard(m, tab) {
    const card = ensureVramCard();
    const show = tab === "monitor" || tab === "about";
    card.hidden = !show;
    document.body.classList.toggle("vf-open", show && !card.classList.contains("is-collapsed"));
    if (!show || !m) return;
    const live = m.live || {};
    const eng = m.engine || {};
    const v = eng.vram || {};
    const hw = m.hardware || {};
    if (hw.gpu_mem_total != null) VF.total = Math.round(hw.gpu_mem_total / (1024 * 1024));

    const unloaded = live.state === "unloaded";
    const parked = Boolean(eng.parked || v.parked);
    const parkCap = Boolean(eng.device_park_enabled);
    const r = v.reserve_mib;
    let mode = "默认", on = "";
    if (parked) { mode = "已休眠 (保KV)"; on = "vf-unload"; }
    else if (unloaded) { mode = "已卸载"; on = "vf-unload-full"; }
    else if (r != null && r === toReserve(VF.fast)) { mode = "高"; on = "vf-fast"; }
    else if (r != null && r === toReserve(VF.mid)) { mode = "中"; on = "vf-mid"; }
    else if (r != null && r === toReserve(VF.zero)) { mode = "低"; on = "vf-zero"; }
    else if (r != null) { mode = `预留 ${fmtNum(r)} MiB`; }

    card.querySelector("#vf-mode").textContent = mode;
    const uBtn = card.querySelector("#vf-unload");
    const fBtn = card.querySelector("#vf-unload-full");
    if (uBtn) uBtn.textContent = parkCap ? "卸载 (休眠)" : "卸载 (全释放)";
    if (fBtn) fBtn.hidden = !parkCap;
    for (const id of ["vf-fast", "vf-mid", "vf-zero", "vf-unload", "vf-unload-full"]) {
      const b = card.querySelector("#" + id);
      if (b) b.dataset.on = on === id ? "1" : "0";
    }

    const gb = (mib) => (mib != null ? `${fmtNum(mib / 1024, 1)} GB` : null);
    const freeMib = hw.gpu_mem_total != null && hw.gpu_mem_used != null
      ? (hw.gpu_mem_total - hw.gpu_mem_used) / (1024 * 1024)
      : (v.vram_free_mib ?? eng.vram_free_mib);
    const visRow = card.querySelector("#vf-vision-row");
    const visElastic = Boolean(eng.vision_elastic);
    const visIdle = eng.vision_elastic_idle_s;
    if (visRow) {
      visRow.hidden = !visElastic;
      if (visElastic) {
        const b0 = card.querySelector("#vf-vis-0");
        const b120 = card.querySelector("#vf-vis-120");
        const bKeep = card.querySelector("#vf-vis-keep");
        if (b0) b0.dataset.on = visIdle != null && visIdle === 0 ? "1" : "0";
        if (b120) b120.dataset.on = visIdle != null && visIdle > 0 ? "1" : "0";
        if (bKeep) bKeep.dataset.on = visIdle != null && visIdle < 0 ? "1" : "0";
      }
    }

    const cvecLoaded = Boolean(eng.projection_loaded || (eng.cvec && String(eng.cvec) !== "0"));
    const cvecOn = cvecLoaded ? (eng.projection_enabled !== false) : false;
    cvecState.loaded = cvecLoaded;
    cvecState.enabled = cvecOn;
    syncCvecUi();

    const dp = eng.device_park || {};
    const rows = [
      ["空闲显存", gb(freeMib)],
      ["专家缓存", v.expert_cache_mib != null ? `${gb(v.expert_cache_mib)} / ${gb(v.expert_cache_full_mib)}` : null],
      ["当前预留", r != null ? `${fmtNum(r)} MiB` : null],
      ["整卡占用", hw.gpu_mem_used != null ? gb(hw.gpu_mem_used / (1024 * 1024)) : null],
      ["Strata 占用", hw.gpu_strata_used != null ? gb(hw.gpu_strata_used) : null],
      ["去拒绝破解", cvecLoaded ? (cvecOn ? "开启 (正交投影)" : "关闭 (原版无损)") : null],
      ["视觉模型", visElastic ? `${eng.vision_alive ? "已加载" : "待命"} (${visIdle < 0 ? "常驻不卸" : (visIdle === 0 ? "用完即卸" : `${Math.round(visIdle)}s`)})` : null],
      ["休眠快照", parked && dp.host_bytes ? `${fmtNum(dp.host_bytes / 1073741824, 2)} GB` : null],
      ["推理翻译", m.reasoning_translation ? (m.reasoning_translation.enabled ? `开启 (${m.reasoning_translation.backend})` : "关闭") : null],
    ].filter(([, val]) => val != null);

    card.querySelector("#vf-facts").innerHTML = rows
      .map(([k, val]) => `<div class="vf-fact"><span class="muted">${escHtml(k)}</span><span>${escHtml(val)}</span></div>`)
      .join("");
    const elastic = Boolean(v.elastic || eng.vram_elastic);
    card.querySelector("#vf-note").textContent = elastic
      ? (parkCap
        ? "高/中/低与 revar_monitor 同步；休眠释放显存保留进程与 KV (2-4s 秒醒)，完全卸载退出进程。"
        : "与 revar_monitor 高/中/低 按钮双向同步；低档让出显存给 ComfyUI，卸载释放整卡。")
      : "未启用 vram_elastic，仅卸载可用。";
    const rtLink = card.querySelector("#vf-rt-link");
    rtLink.hidden = !m.reasoning_translation;
  }

  // ------------------------------------------------------------------ 3. Live Batch Concurrency & Aggregate Decode Strip
  const BATCH_STATE = { peakTokS: 0, since: null };

  function fmtK(n) {
    if (n == null || !Number.isFinite(n)) return "";
    return n >= 1000 ? `${(n / 1000).toFixed(1)}k` : String(Math.round(n));
  }

  function ensureBatchStrip() {
    let el = document.getElementById("ext-batch-strip");
    if (el) return el;
    const stateCard = document.querySelector("#view-monitor .state-card");
    if (!stateCard) return null;
    el = document.createElement("div");
    el.id = "ext-batch-strip";
    el.className = "ext-batch-strip";
    el.hidden = true;
    stateCard.appendChild(el);
    return el;
  }

  function renderBatchStrip(m, tab) {
    const el = ensureBatchStrip();
    if (!el) return;
    const live = (m && m.live) || {};
    const par = Number(live.parallel || 0);
    const show = tab === "monitor" && par > 1;
    el.hidden = !show;
    if (!show) return;

    const totalsSince = m && m.totals ? m.totals.since : null;
    if (totalsSince != null && BATCH_STATE.since !== totalsSince) {
      BATCH_STATE.since = totalsSince;
      BATCH_STATE.peakTokS = 0;
    }

    const slots = Array.isArray(live.slots) ? live.slots : [];
    const activeSlots = slots.filter((s) => s && s.state && s.state !== "idle").length;
    const decodingSlots = slots.filter((s) => s && s.state === "decoding");
    const waiting = Number(live.waiting || 0);
    const outside = Number(live.outside_slots || 0);
    const queued = Math.max(waiting, outside);

    const histTok = Array.isArray(m && m.history && m.history.tok_s)
      ? m.history.tok_s.filter((v) => typeof v === "number" && Number.isFinite(v) && v > 0)
      : [];
    const winPeak = histTok.length ? Math.max(...histTok) : 0;
    const slotsSum = decodingSlots.reduce((acc, s) => acc + (typeof s.tok_s === "number" && s.tok_s > 0 ? s.tok_s : 0), 0);

    // live.tok_s is the server's sliding-window aggregate across all emitting slots when state === "generating".
    // When one slot is reading (so live.state === "reading" and live.tok_s is null), fall back to the sum of active decoding slots.
    let aggNow = null;
    if (live.state === "generating" && typeof live.tok_s === "number" && live.tok_s > 0) {
      aggNow = live.tok_s;
    } else if (slotsSum > 0) {
      aggNow = slotsSum;
    }
    const maxNow = Math.max(aggNow || 0, winPeak);
    if (maxNow > BATCH_STATE.peakTokS) BATCH_STATE.peakTokS = maxNow;

    const slotPills = slots.map((s) => {
      const idx = s.slot != null ? s.slot : "?";
      const st = s.state || "idle";
      if (st === "decoding") {
        const rate = typeof s.tok_s === "number" ? `${fmtNum(s.tok_s, 1)} t/s` : "解码中";
        const ctx = s.prompt_tokens ? ` · ${fmtK(s.prompt_tokens)}` : "";
        return `<span class="ext-slot-pill ext-slot-pill--dec">槽${escHtml(idx)} ${escHtml(rate)}${escHtml(ctx)}</span>`;
      }
      if (st === "reading") {
        const ctx = s.prompt_total ? `${fmtK(s.prompt_read)}/${fmtK(s.prompt_total)}` : fmtK(s.prompt_tokens);
        return `<span class="ext-slot-pill ext-slot-pill--read">槽${escHtml(idx)} 预填充${ctx ? " " + escHtml(ctx) : ""}</span>`;
      }
      return `<span class="ext-slot-pill ext-slot-pill--idle">槽${escHtml(idx)} 空闲</span>`;
    }).join("");

    const aggText = aggNow != null ? `${fmtNum(aggNow, 1)} tok/s` : "空闲";
    const peakParts = [];
    if (winPeak > 0) peakParts.push(`近1分峰值 ${fmtNum(winPeak, 1)}`);
    if (BATCH_STATE.peakTokS > winPeak + 0.5) peakParts.push(`本页峰值 ${fmtNum(BATCH_STATE.peakTokS, 1)}`);
    const waitHtml = queued > 0 ? `<span class="ext-batch-wait">槽外排队 ${escHtml(queued)}</span>` : "";

    el.innerHTML =
      `<div class="ext-batch-main">` +
        `<span class="ext-batch-kv"><span class="muted">并发槽</span><strong>${escHtml(activeSlots)}/${escHtml(par)}</strong></span>` +
        waitHtml +
        `<span class="ext-batch-kv"><span class="muted">聚合解码</span><strong class="ext-batch-agg${aggNow != null ? " is-live" : ""}">${escHtml(aggText)}</strong></span>` +
        (peakParts.length ? `<span class="ext-batch-peak muted">${escHtml(peakParts.join(" · "))} tok/s</span>` : "") +
      `</div>` +
      (slotPills ? `<div class="ext-batch-slots">${slotPills}</div>` : "");
  }

  window.addEventListener("strata:metrics", (ev) => {
    const d = ev.detail || {};
    const eng = (d.metrics && d.metrics.engine) || {};
    const loaded = Boolean(eng.projection_loaded || (eng.cvec && String(eng.cvec) !== "0"));
    cvecState.loaded = loaded;
    cvecState.enabled = loaded ? (eng.projection_enabled !== false) : false;
    syncCvecUi();
    renderVramCard(d.metrics, d.tab);
    renderBatchStrip(d.metrics, d.tab);
  });

  window.StrataLocalExt = {
    renderProfilesField,
    readProfilesField,
  };
})();
