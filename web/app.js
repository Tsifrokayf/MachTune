import { icon } from "./assets/icons.js";
import { mountTelemetryShader } from "./shaders/telemetry_wave.js";

if (!("switch" in HTMLInputElement.prototype)) {
  document.documentElement.classList.add("no-native-switch");
}

const fmtInt = new Intl.NumberFormat("ru-RU");
const fmtDec = new Intl.NumberFormat("ru-RU", { maximumFractionDigits: 1 });
const fmtTime = new Intl.DateTimeFormat("ru-RU", {
  hour: "2-digit",
  minute: "2-digit",
  second: "2-digit",
});

// ============================================================================
// Dual RPC Bridge (WKWebView native + Node dev preview)
// ============================================================================
const pendingCalls = new Map();
let callSeq = 1;

window.__machTuneResolve = (payload) => {
  if (!payload || !payload.id) return;
  const entry = pendingCalls.get(payload.id);
  if (!entry) return;
  pendingCalls.delete(payload.id);
  entry.resolve(payload.result);
};

window.__machTuneRefresh = () => refreshSnapshot(true);

async function rpc(method, params = {}) {
  const wk = window.webkit?.messageHandlers?.machTune;
  if (wk) {
    return new Promise((resolve, reject) => {
      const id = String(callSeq++);
      const timer = setTimeout(() => {
        if (pendingCalls.has(id)) {
          pendingCalls.delete(id);
          reject(new Error("Таймаут ответа системного движка"));
        }
      }, 65000);
      pendingCalls.set(id, {
        resolve: (res) => {
          clearTimeout(timer);
          resolve(res);
        },
      });
      wk.postMessage({ id, method, params });
    });
  }

  const res = await fetch("/api/rpc", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ method, params }),
  });
  if (!res.ok) throw new Error("HTTP " + res.status);
  return res.json();
}

// ============================================================================
// State & Views
// ============================================================================
const VIEWS = {
  overview: {
    title: "Обзор системы",
    subtitle: "Живая телеметрия Apple Silicon, авто-режимы и экономия ресурсов",
  },
  display: {
    title: "Экран, звук и UI",
    subtitle: "HiDPI CoreGraphics, дизеринг AppleCLCD2, Metal FPS HUD, анимации и CoreAudio HFP Guard",
  },
  startup: {
    title: "Swap, Eco и фон",
    subtitle: "Компрессор ОЗУ, умный Eco-режим приложений, E-ядра taskpolicy, заморозка и автозагрузка",
  },
  network: {
    title: "Сеть, ядро и сон",
    subtitle: "Подавление джиттера awdl0, DNS-пресеты, VPN-туннели, ваттметр, caffeinate и sysctl",
  },
  hardware: {
    title: "Диск и железо",
    subtitle: "Безопасная очистка кэшей, Spotlight, локальные снимки APFS и паспорт Apple Silicon",
  },
  log: {
    title: "Журнал и откат",
    subtitle: "История системных команд, тема оформления и возврат к исходному снимку",
  },
};

const state = {
  view: "overview",
  snapshot: null,
  procSort: "rss",
  agentFilter: "recommended",
  agentQuery: "",
  themeChoice: "system",
  selectedCaches: new Set(["xcode_dd", "homebrew", "yandex_cache", "chrome_cache", "npm_cache", "pip_uv_cache", "uv_cache", "user_logs"]),
  shaderMetrics: { cpu: 0.2, mem: 0.5, gpu: 0.15, theme: 1.0 },
  stickyFlaggedProcs: new Map(),
  findingsPinned: false,
  findingsHoverLock: false,
  findingsPendingRender: false,
  procHoverLock: false,
  procPendingRender: false,
  pollTimer: 0,
  pollTick: 0,
};

function hydrateIcons(root = document) {
  for (const el of root.querySelectorAll("[data-icon]")) {
    const name = el.getAttribute("data-icon");
    const size = el.closest(".topbar, .panel-header, .metric-head") ? 17 : 16;
    el.innerHTML = icon(name, size);
  }
}

function esc(str) {
  return String(str ?? "")
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

// ============================================================================
// Theme Management (Modern Web Guidance)
// ============================================================================
const darkQuery = window.matchMedia("(prefers-color-scheme: dark)");

function getEffectiveDark() {
  if (state.themeChoice === "dark") return true;
  if (state.themeChoice === "light") return false;
  return darkQuery.matches;
}

function updateSegClip(segEl, activeIndex, count) {
  const layer = segEl?.querySelector(".seg-active-layer");
  if (!layer) return;
  const pct = 100 / count;
  const left = activeIndex * pct;
  const right = 100 - (activeIndex + 1) * pct;
  layer.style.clipPath = `inset(0 ${right.toFixed(2)}% 0 ${left.toFixed(2)}% round 5px)`;
}

function applyThemeChoice(choice, persist = true) {
  const valid = choice === "light" || choice === "dark" ? choice : "system";
  state.themeChoice = valid;
  const meta = document.querySelector('meta[name="color-scheme"]');
  if (meta) meta.content = valid === "system" ? "light dark" : valid;
  if (persist) {
    try {
      if (valid === "system") localStorage.removeItem("color-scheme");
      else localStorage.setItem("color-scheme", valid);
    } catch (_) {}
  }

  state.shaderMetrics.theme = getEffectiveDark() ? 1.0 : 0.0;
  shaderCtrl?.nudge();

  if (window.webkit?.messageHandlers?.machTune) {
    rpc("setAppearance", { mode: valid }).catch(() => {});
  }

  const seg = document.getElementById("theme-seg");
  if (seg) {
    const order = ["system", "light", "dark"];
    const idx = Math.max(0, order.indexOf(valid));
    seg.querySelectorAll("[data-theme-choice]").forEach((btn, i) => {
      btn.setAttribute("aria-checked", i === idx ? "true" : "false");
    });
    updateSegClip(seg, idx, 3);
  }
}

darkQuery.addEventListener("change", () => {
  state.shaderMetrics.theme = getEffectiveDark() ? 1.0 : 0.0;
  shaderCtrl?.nudge();
});

// ============================================================================
// Top-Layer <dialog> Confirmation + Popover Toasts (Modern Web Guidance)
// ============================================================================
const confirmDialog = document.getElementById("confirm-dialog");
let supportsDisplayTransition;

function canTransitionDisplay() {
  if (supportsDisplayTransition !== undefined) return supportsDisplayTransition;
  if (!window.CSS?.supports?.("transition-behavior", "allow-discrete") || !document.body) return false;
  const probe = document.createElement("div");
  probe.style.cssText = "transition: display 1s allow-discrete !important; display: block;";
  document.body.appendChild(probe);
  getComputedStyle(probe).display;
  probe.style.display = "none";
  supportsDisplayTransition = getComputedStyle(probe).display === "block";
  probe.remove();
  return supportsDisplayTransition;
}

function supportsTopLayerExit() {
  return Boolean(window.CSS?.supports?.("overlay", "auto") && canTransitionDisplay());
}

async function closeTopLayer(el, isDialog = true) {
  if (!supportsTopLayerExit()) {
    el.setAttribute("data-closing", "");
    const anims = el.getAnimations({ subtree: true });
    if (anims.length > 0) {
      await Promise.race([
        Promise.allSettled(anims.map((a) => a.finished)),
        new Promise((r) => setTimeout(r, 350)),
      ]);
    }
    if (!el.hasAttribute("data-closing")) return;
    el.removeAttribute("data-closing");
  }
  if (isDialog) {
    if (el.open) el.close();
  } else {
    try { el.hidePopover(); } catch (_) {}
  }
}

if (confirmDialog && !("closedBy" in HTMLDialogElement.prototype)) {
  const outside = (e) => {
    const r = confirmDialog.getBoundingClientRect();
    return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
  };
  let downOutside = false;
  confirmDialog.addEventListener("pointerdown", (e) => { downOutside = outside(e); });
  confirmDialog.addEventListener("pointerup", (e) => {
    if (downOutside && outside(e)) closeTopLayer(confirmDialog, true);
  });
}

confirmDialog?.addEventListener("cancel", (e) => {
  e.preventDefault();
  closeTopLayer(confirmDialog, true);
});

function askConfirm({ title, body, confirmLabel = "Подтвердить" }) {
  return new Promise((resolve) => {
    document.getElementById("confirm-dialog-title").textContent = title;
    document.getElementById("confirm-dialog-body").textContent = body;
    document.getElementById("confirm-dialog-submit").textContent = confirmLabel;
    confirmDialog.returnValue = "";
    confirmDialog.addEventListener(
      "close",
      () => {
        const confirmed = confirmDialog.returnValue === "confirm";
        confirmDialog.returnValue = "";
        resolve(confirmed);
      },
      { once: true }
    );
    confirmDialog.showModal();
  });
}

let toastCounter = 0;

function showToast(message, type = "ok") {
  const region = document.getElementById("toast-region");
  const announcer = document.getElementById("sr-announcer");
  if (!region) return;

  for (const old of region.querySelectorAll(".toast-item")) {
    try { old.hidePopover(); } catch (_) {}
    old.remove();
  }

  const id = `toast-${++toastCounter}`;
  const el = document.createElement("div");
  el.id = id;
  el.className = `toast-item ${type === "err" ? "is-err" : "is-ok"}`;
  el.setAttribute("popover", "manual");
  el.innerHTML = `
    <span class="toast-icon">${icon(type === "err" ? "warning" : "check", 16)}</span>
    <span class="toast-msg"></span>
    <button type="button" class="toast-close" popovertarget="${id}" popovertargetaction="hide" aria-label="Закрыть уведомление">
      ${icon("x", 14)}
    </button>
  `;
  el.querySelector(".toast-msg").textContent = message;
  region.appendChild(el);

  try { el.showPopover(); } catch (_) { el.classList.add(":popover-open"); }

  if (typeof document.ariaNotify === "function") {
    document.ariaNotify(message);
  } else if (announcer) {
    announcer.textContent = "";
    requestAnimationFrame(() => { announcer.textContent = message; });
  }

  let hideTimer = setTimeout(() => dismissToast(el), type === "err" ? 6500 : 4200);
  el.addEventListener("pointerenter", () => clearTimeout(hideTimer));
  el.addEventListener("focusin", () => clearTimeout(hideTimer));
  el.addEventListener("pointerleave", () => { hideTimer = setTimeout(() => dismissToast(el), 2200); });
  el.querySelector(".toast-close").addEventListener("click", (e) => {
    e.preventDefault();
    clearTimeout(hideTimer);
    dismissToast(el);
  });
}

async function dismissToast(el) {
  if (!el.isConnected) return;
  await closeTopLayer(el, false);
  el.remove();
}

// ============================================================================
// Navigation & Drawer
// ============================================================================
const railEl = document.getElementById("app-rail");
const backdropEl = document.getElementById("rail-backdrop");
const menuBtn = document.getElementById("btn-menu");

function setDrawerOpen(open) {
  railEl.classList.toggle("is-open", open);
  backdropEl.hidden = !open;
  menuBtn.setAttribute("aria-expanded", open ? "true" : "false");
}

menuBtn?.addEventListener("click", () => setDrawerOpen(!railEl.classList.contains("is-open")));
backdropEl?.addEventListener("click", () => setDrawerOpen(false));

function switchView(viewId, updateHash = true) {
  if (!VIEWS[viewId]) viewId = "overview";
  state.view = viewId;

  document.getElementById("view-title").textContent = VIEWS[viewId].title;
  document.getElementById("view-subtitle").textContent = VIEWS[viewId].subtitle;

  for (const a of document.querySelectorAll(".nav-item")) {
    if (a.dataset.view === viewId) a.setAttribute("aria-current", "page");
    else a.removeAttribute("aria-current");
  }
  for (const pane of document.querySelectorAll(".view-pane")) {
    pane.hidden = pane.dataset.viewPane !== viewId;
  }
  const mainScroll = document.getElementById("main-content");
  if (mainScroll) mainScroll.scrollTop = 0;
  if (updateHash && window.location.hash !== `#${viewId}`) {
    history.replaceState(null, "", `#${viewId}`);
  }
  setDrawerOpen(false);
  if (viewId === "startup" || viewId === "hardware") {
    refreshSnapshot(true);
  }
}

document.querySelectorAll(".nav-item").forEach((link) => {
  link.addEventListener("click", (e) => {
    e.preventDefault();
    switchView(link.dataset.view);
  });
});

window.addEventListener("hashchange", () => {
  const h = window.location.hash.replace("#", "");
  if (VIEWS[h]) switchView(h, false);
});

const VIEW_ORDER = ["overview", "display", "startup", "network", "hardware", "log"];
window.addEventListener("keydown", (e) => {
  if ((e.metaKey || e.ctrlKey) && e.key >= "1" && e.key <= "6") {
    e.preventDefault();
    switchView(VIEW_ORDER[Number(e.key) - 1]);
  } else if (e.key === "Escape" && railEl.classList.contains("is-open")) {
    setDrawerOpen(false);
  }
});

// ============================================================================
// WebGL2 Live Telemetry Shader
// ============================================================================
const shaderCanvas = document.getElementById("telemetry-canvas");
const shaderCtrl = mountTelemetryShader(shaderCanvas, () => state.shaderMetrics);

const btnShaderToggle = document.getElementById("btn-shader-toggle");
btnShaderToggle?.addEventListener("click", () => {
  const nextPaused = !shaderCtrl.isPaused();
  shaderCtrl.setPaused(nextPaused);
  btnShaderToggle.setAttribute("aria-pressed", nextPaused ? "true" : "false");
  btnShaderToggle.setAttribute(
    "aria-label",
    nextPaused ? "Возобновить визуализацию нагрузки" : "Приостановить визуализацию нагрузки"
  );
  btnShaderToggle.innerHTML = `${icon(nextPaused ? "play" : "pause", 15)}<span>${nextPaused ? "Старт" : "Пауза"}</span>`;
});

// ============================================================================
// Renderers
// ============================================================================
function renderSnapshot(rawSnap, { forceLists = false } = {}) {
  if (!rawSnap) return;
  const prev = state.snapshot || {};
  const snap = {
    ...prev,
    ...rawSnap,
    processes: rawSnap.processes ?? prev.processes,
    startup: rawSnap.startup ?? prev.startup,
    storage: rawSnap.storage ?? prev.storage,
    guiApps: rawSnap.guiApps ?? prev.guiApps,
    ssdSmart: rawSnap.ssdSmart ?? prev.ssdSmart,
    listeningPorts: rawSnap.listeningPorts ?? prev.listeningPorts,
    appleDaemons: rawSnap.appleDaemons ?? prev.appleDaemons,
  };
  state.snapshot = snap;
  if (rawSnap.processes) {
    updateStickyFlaggedProcs(rawSnap.processes);
  }

  const hw = snap.hardware || {};
  const cpu = snap.cpu || {};
  const mem = snap.memory || {};
  const gpu = snap.gpu || {};
  const batt = snap.battery || {};
  const disk = snap.disk || {};
  const therm = snap.thermal || {};
  const hist = snap.history || {};
  const net = snap.network || {};
  const wifiRadio = snap.wifiRadio || {};
  const disp = snap.display || {};
  const mouse = snap.mouse || {};
  const audio = snap.audio || {};
  const caff = snap.caffeinate || {};
  const focus = snap.focus8GB || {};
  const wd = snap.watchdog || {};
  const auto = snap.automation || {};
  const ui = snap.uiDefaults || {};
  const ksys = snap.kernelSysctl || {};
  const pm = snap.pmset || {};

  // Drive WebGL2 shader from real metrics
  state.shaderMetrics.cpu = Math.min(1, Math.max(0, (cpu.total || 0) / 100));
  state.shaderMetrics.mem = Math.min(1, Math.max(0, mem.pressureRatio || 0));
  state.shaderMetrics.gpu = Math.min(1, Math.max(0, (gpu.utilPct || 0) / 100));
  state.shaderMetrics.theme = getEffectiveDark() ? 1.0 : 0.0;
  if (shaderCtrl.isPaused()) shaderCtrl.nudge();

  // Sidebar footer (dynamic real chip name!)
  const chipShort = hw.chipShort || (hw.chip || "").replace(/^Apple\s+/i, "") || "Mac";
  const hwSub = [hw.chip, hw.ramGB ? `${hw.ramGB}\u00a0ГБ` : ""].filter(Boolean).join(" / ");
  document.getElementById("rail-hw-label").textContent = hwSub || "Apple Silicon";
  document.getElementById("rail-mem-mini").textContent = `${fmtDec.format((mem.usedMB || 0) / 1024)} / ${fmtDec.format((mem.swapUsedMB || 0) / 1024)}\u00a0ГБ`;
  const railSocKey = document.getElementById("rail-soc-key");
  if (railSocKey) railSocKey.textContent = `SoC ${chipShort}`;
  const railTemp = document.getElementById("rail-temp-mini");
  if (railTemp) {
    railTemp.textContent = (therm.socMaxC || 0) > 10 ? `${fmtDec.format(therm.socMaxC)}°C · ${therm.thermalLabel || "Норма"}` : `${fmtDec.format(disk.writtenGB || 0)}\u00a0ГБ`;
  }
  const thermChipTitle = document.getElementById("therm-chip-title");
  if (thermChipTitle) thermChipTitle.textContent = chipShort;
  const tSocLabel = document.getElementById("t-soc-label");
  if (tSocLabel) tSocLabel.textContent = `SoC ${chipShort} (пик)`;
  const findingsDesc = document.getElementById("findings-desc");
  if (findingsDesc && hw.ramGB) {
    findingsDesc.textContent = `Живой анализ нагрузки на ${hw.ramGB}\u00a0ГБ ОЗУ, GPU и фоновые агенты. Список ставится на паузу при наведении курсора.`;
  }
  const battW = Math.abs(batt.battWatts || 0);
  document.getElementById("rail-batt-mini").textContent = batt.present ? `${batt.currentPct}% (${fmtDec.format(battW)}\u00a0Вт)` : "AC";

  // Shader overlay pills
  document.getElementById("sh-cpu").textContent = `${fmtDec.format(cpu.total || 0)}%`;
  document.getElementById("sh-gpu").textContent = `${gpu.utilPct || 0}%`;
  document.getElementById("sh-mem").textContent = `${Math.round((mem.pressureRatio || 0) * 100)}%`;
  document.getElementById("sh-power").textContent = batt.present ? `${batt.currentPct}%, ${fmtDec.format(battW)}\u00a0Вт` : "AC";
  const shTemp = document.getElementById("sh-temp");
  if (shTemp) shTemp.textContent = (therm.socMaxC || 0) > 10 ? `${fmtDec.format(therm.socMaxC)}°C` : "-";
  const loadStr = Array.isArray(cpu.loadAvg) ? cpu.loadAvg.map((v) => fmtDec.format(v)).join(" / ") : "-";
  document.getElementById("sh-summary").textContent =
    `${hw.model || "Mac"}, Load ${loadStr}, Swap ${fmtInt.format(mem.swapUsedMB || 0)}\u00a0МБ, awdl0 ${net.awdlUp ? "активен" : "выкл"}`;

  // 4 KPI Cards + live sparklines
  const cpuEl = document.getElementById("m-cpu-total");
  cpuEl.textContent = `${fmtDec.format(cpu.total || 0)}%`;
  cpuEl.className = "metric-value mono" + ((cpu.total || 0) > 65 ? " is-danger" : (cpu.total || 0) > 40 ? " is-warn" : "");
  document.getElementById("m-cpu-sub").textContent = `user ${fmtDec.format(cpu.user || 0)}%, sys ${fmtDec.format(cpu.sys || 0)}% · LA ${fmtDec.format(cpu.loadAvg?.[0] ?? 0)}`;

  const memEl = document.getElementById("m-mem-used");
  memEl.textContent = `${fmtDec.format((mem.usedMB || 0) / 1024)}\u00a0ГБ`;
  memEl.className = "metric-value mono" + ((mem.swapUsedMB || 0) > 2048 ? " is-danger" : (mem.swapUsedMB || 0) > 1024 ? " is-warn" : "");
  document.getElementById("m-mem-sub").textContent =
    `Swap ${fmtInt.format(mem.swapUsedMB || 0)}\u00a0МБ (${fmtDec.format(mem.swapWriteMBs || 0)}\u00a0МБ/с) · Сжато ${fmtInt.format(mem.compressedMB || 0)}\u00a0МБ`;

  const gpuEl = document.getElementById("m-gpu-util");
  gpuEl.textContent = `${gpu.utilPct || 0}%`;
  gpuEl.className = "metric-value mono" + ((gpu.utilPct || 0) > 30 ? " is-warn" : "");
  document.getElementById("m-gpu-sub").textContent =
    `${gpu.cores || "?"}\u00a0ядер · В работе ${fmtInt.format(gpu.inUseMB || 0)}\u00a0МБ (выд. ${fmtInt.format(gpu.allocMB || 0)})`;

  const ssdEl = document.getElementById("m-ssd-written");
  if ((therm.socMaxC || 0) > 10) {
    ssdEl.textContent = `${fmtDec.format(therm.socMaxC)}°C`;
    ssdEl.className = "metric-value mono" + (therm.socMaxC > 82 ? " is-danger" : therm.socMaxC > 68 ? " is-warn" : "");
    document.getElementById("m-ssd-sub").textContent =
      `NAND ${fmtDec.format(therm.nandC || 0)}°C · Свободно ${fmtDec.format(disk.freeGB || 0)}\u00a0ГБ`;
  } else {
    ssdEl.textContent = `${fmtDec.format(disk.writtenGB || 0)}\u00a0ГБ`;
    ssdEl.className = "metric-value mono" + ((disk.writtenGB || 0) > 100 ? " is-warn" : "");
    document.getElementById("m-ssd-sub").textContent =
      `Свободно ${fmtDec.format(disk.freeGB || 0)}\u00a0ГБ · Батарея ${fmtDec.format(batt.tempC || 0)}°C`;
  }

  renderSparkline("sp-cpu", hist.cpu, 0, 100);
  renderSparkline("sp-swap", hist.swapMB, 0, Math.max(4096, mem.swapTotalMB || 4096));
  renderSparkline("sp-gpu", hist.gpu, 0, 100);
  renderSparkline("sp-temp", hist.socTempC, 30, 100);

  // Overview automation toggles
  const ecoApps = auto.smartEcoApps || [];
  const swWpEco = document.getElementById("sw-wp-eco-quick");
  if (swWpEco) swWpEco.checked = ecoApps.includes("Dynamic Wallpaper");
  const swWd = document.getElementById("sw-watchdog");
  if (swWd) swWd.checked = Boolean(auto.autoWatchdog);
  const swMb = document.getElementById("sw-menubar");
  if (swMb) swMb.checked = auto.menuBar !== false;
  const swBattAuto = document.getElementById("sw-batt-auto");
  if (swBattAuto) swBattAuto.checked = Boolean(auto.batteryAutoProfile);
  const swLaunch = document.getElementById("sw-launch-login");
  if (swLaunch) swLaunch.checked = Boolean(auto.launchAtLogin);

  const wdTag = document.getElementById("watchdog-status-tag");
  if (wdTag) {
    if (auto.activeTrigger) {
      wdTag.textContent = `Активен: ${auto.activeTrigger}`;
      wdTag.className = "status-tag status-ok mono";
    } else if (auto.autoWatchdog) {
      wdTag.textContent = "Следит за играми";
      wdTag.className = "status-tag status-ok";
    } else {
      wdTag.textContent = "Выключен";
      wdTag.className = "status-tag status-neutral";
    }
  }

  renderFocus8GB(focus);
  renderWatchdogBuilder(wd);
  renderPresets(snap);
  renderFindings(snap, forceLists);
  renderDisplayAndAudio(disp, ui, audio, mouse);
  renderSwapAndEco(mem, snap.guiApps, auto);
  if (snap.processes) renderProcesses(snap.processes, forceLists);
  if (snap.appleDaemons) renderAppleDaemons(snap.appleDaemons);
  if (snap.startup) renderStartup(snap.startup);
  renderNetworkPowerKernel(net, ksys, pm, batt, caff, hw, wifiRadio, snap.listeningPorts);
  if (snap.storage) renderStorageAndSpotlight(snap.storage);
  renderThermalAndSmart(therm, snap.ssdSmart);
  renderHardwareSecurity(hw, gpu, batt, disk);
  renderUpdater(snap.updater, snap.author);
  renderAuditLog(snap.auditLog || []);
}

function renderSparkline(svgId, series, floorMin, ceilHint) {
  const svg = document.getElementById(svgId);
  if (!svg || !Array.isArray(series) || series.length < 2) {
    if (svg) svg.innerHTML = "";
    return;
  }
  const w = 160, h = 22;
  const dataMin = Math.min(...series);
  const dataMax = Math.max(...series);
  const rawSpan = Math.max(4, dataMax - dataMin);
  const lo = Math.max(floorMin, dataMin - rawSpan * 0.25);
  const hi = Math.max(lo + Math.max(8, (ceilHint - floorMin) * 0.12), dataMax + rawSpan * 0.2);
  const span = Math.max(1, hi - lo);
  const pts = series.map((v, i) => {
    const x = (i / (series.length - 1)) * w;
    const norm = Math.max(0, Math.min(1, (v - lo) / span));
    const y = h - 2 - norm * (h - 5);
    return `${x.toFixed(1)},${y.toFixed(1)}`;
  });
  const line = pts.join(" ");
  const area = `0,${h} ${line} ${w},${h}`;
  svg.innerHTML = `<polygon class="sparkline-area" points="${area}"/><polyline class="sparkline-line" points="${line}"/>`;
}

function renderFocus8GB(focus) {
  const badge = document.getElementById("focus-status-badge");
  const btn = document.getElementById("btn-focus-8gb");
  const isOn = Boolean(focus.active);
  if (badge) {
    badge.textContent = isOn
      ? `На паузе ${focus.frozenCount || 0} · ~${fmtInt.format(focus.savedMB || 0)}\u00a0МБ`
      : "Выключен";
    badge.className = `status-tag mono ${isOn ? "status-ok" : "status-neutral"}`;
  }
  if (btn && !btn.disabled) {
    btn.className = isOn ? "btn btn-preset-active" : "btn btn-primary";
    btn.innerHTML = `${icon(isOn ? "play" : "lightning", 15)}<span>${isOn ? "Разморозить всё" : "Включить фокус"}</span>`;
  }
  const host = document.getElementById("focus-apps-chips");
  if (host) {
    const defaults = ["Yandex", "Google Chrome", "AyuGram", "Telegram", "Dynamic Wallpaper", "Discord", "Spotify", "Slack"];
    const activeSet = new Set(focus.targetApps || []);
    const allApps = [...new Set([...defaults, ...activeSet])];
    host.innerHTML = "";
    for (const appName of allApps) {
      const b = document.createElement("button");
      const checked = activeSet.has(appName);
      b.type = "button";
      b.className = `chip-btn focus-chip ${checked ? "is-active" : ""}`;
      b.textContent = appName;
      b.addEventListener("click", async () => {
        const res = await rpc("setFocusApp", { appName, enabled: !checked });
        if (res?.data) renderSnapshot(res.data);
        showToast(res?.message || "Группа фокуса обновлена", res?.ok ? "ok" : "err");
      });
      host.appendChild(b);
    }
  }
}

function renderWatchdogBuilder(wd) {
  const apps = wd.apps || [];
  const actions = wd.actions || {};
  const cnt = document.getElementById("wd-rules-count");
  if (cnt) cnt.textContent = `${apps.length} прил.`;

  const chips = document.getElementById("wd-apps-chips");
  if (chips) {
    chips.innerHTML = "";
    for (const name of apps) {
      const span = document.createElement("span");
      span.className = "mono-badge";
      span.innerHTML = `<span>${esc(name)}</span><button type="button" class="chip-remove" aria-label="Убрать ${esc(name)}">×</button>`;
      span.querySelector("button").addEventListener("click", async () => {
        const res = await rpc("updateWatchdogRules", { removeApp: name });
        if (res?.data) renderSnapshot(res.data);
        showToast(res?.message || "Удалено", res?.ok ? "ok" : "err");
      });
      chips.appendChild(span);
    }
  }
  const setChk = (id, v) => {
    const el = document.getElementById(id);
    if (el) el.checked = Boolean(v);
  };
  setChk("chk-wd-wp", actions.pauseWallpaper !== false);
  setChk("chk-wd-focus", actions.freezeFocus);
  setChk("chk-wd-hud", actions.metalHud);
  setChk("chk-wd-caff", actions.caffeinate !== false);
}

function updateStickyFlaggedProcs(procs) {
  const now = Date.now();
  const HOLD_MS = 30000;
  const byPid = new Map();
  for (const p of procs) {
    byPid.set(p.pid, p);
    if (p.flagged && p.canQuit && !/Dynamic Wallpaper/i.test(p.name) && p.powerMode === "normal") {
      const prev = state.stickyFlaggedProcs.get(p.pid);
      state.stickyFlaggedProcs.set(p.pid, {
        proc: p,
        lastFlaggedAt: now,
        peakCpu: Math.max(prev?.peakCpu || 0, p.cpuPct || 0),
      });
    }
  }
  for (const [pid, entry] of state.stickyFlaggedProcs.entries()) {
    const live = byPid.get(pid);
    if (!live || !live.canQuit || live.powerMode !== "normal" || now - entry.lastFlaggedAt > HOLD_MS) {
      state.stickyFlaggedProcs.delete(pid);
    } else {
      entry.proc = live;
      entry.peakCpu = Math.max(entry.peakCpu, live.cpuPct || 0);
    }
  }
}

function computeActivePresets(snap) {
  const net = snap.network || {};
  const ksys = snap.kernelSysctl || {};
  const pm = snap.pmset || {};
  const disp = snap.display || {};
  const ui = snap.uiDefaults || {};
  return {
    streaming: (ksys.tcpAutoRcvBufMax || 0) >= 8388608 && ksys.tcpDelayedAck === 2,
    ssd_silent: pm.powernap === false && pm.hibernatemode === 0 && disp.ditherEnabled === false && ui.fastDock === true,
    llm: (ksys.gpuWiredLimitMB || 0) >= 4096 && ksys.lowpriThrottle === false,
  };
}

function renderPresets(snap) {
  const active = computeActivePresets(snap);
  for (const key of ["streaming", "ssd_silent", "llm"]) {
    const isOn = Boolean(active[key]);
    const badge = document.querySelector(`[data-preset-badge="${key}"]`);
    if (badge) badge.hidden = !isOn;
    const btn = document.querySelector(`[data-preset="${key}"]`);
    if (btn && !btn.disabled) {
      btn.dataset.active = isOn ? "1" : "0";
      btn.textContent = isOn ? "Сбросить" : "Применить";
      btn.className = isOn ? "btn btn-preset-active" : "btn btn-secondary";
    }
  }
}

function renderFindings(snap, force = false) {
  const host = document.getElementById("findings-list");
  if (!host) return;
  if (!force && (state.findingsPinned || state.findingsHoverLock) && host.querySelector(".finding-row")) {
    state.findingsPendingRender = true;
    return;
  }
  state.findingsPendingRender = false;
  const items = [];
  const mem = snap.memory || {};
  const gpu = snap.gpu || {};
  const net = snap.network || {};
  const procs = snap.processes || [];
  const agents = snap.startup?.agents || [];
  const ecoApps = snap.automation?.smartEcoApps || [];

  if ((mem.swapUsedMB || 0) > 1200) {
    items.push({
      severity: "danger",
      tag: `Swap ${fmtInt.format(mem.swapUsedMB)}\u00a0МБ`,
      title: "Высокая нагрузка на файл подкачки",
      desc: `Компрессор сжал ${fmtInt.format(mem.compressedMB)}\u00a0МБ (×${fmtDec.format(mem.compressorRatio || 1)}), сброс в swap записал ~${fmtDec.format(mem.swapWrittenGB)}\u00a0ГБ.`,
      actionLabel: "К Swap и Eco",
      onClick: () => switchView("startup"),
    });
  }

  const wpProc = procs.find((p) => /Dynamic Wallpaper/i.test(p.name) && p.canQuit);
  if (wpProc && !ecoApps.includes("Dynamic Wallpaper") && wpProc.powerMode !== "freeze") {
    items.push({
      severity: "warn",
      tag: `${fmtDec.format(wpProc.cpuPct)}% CPU · ${fmtInt.format(wpProc.rssMB)}\u00a0МБ`,
      title: "Живые обои (Dynamic Wallpaper) грузят GPU в фоне",
      desc: "Включите Умный Eco: обои замрут на текущем кадре (0% GPU), когда поверх открыты окна, и оживут на рабочем столе.",
      actionLabel: "Включить Eco",
      onClick: async () => {
        const res = await rpc("setSmartEcoApp", { appName: "Dynamic Wallpaper", enabled: true });
        if (res?.data) renderSnapshot(res.data, { forceLists: true });
        showToast(res?.message || "Eco включён", res?.ok ? "ok" : "err");
      },
    });
  }

  const stickyEntries = [...state.stickyFlaggedProcs.values()]
    .sort((a, b) => (b.peakCpu + b.proc.rssMB / 25) - (a.peakCpu + a.proc.rssMB / 25));
  const eCoresCnt = snap.hardware?.eCores || 4;
  for (const entry of stickyEntries.slice(0, 4)) {
    const p = entry.proc;
    const cpuLabel = entry.peakCpu > (p.cpuPct || 0) + 3
      ? `пик ${fmtDec.format(entry.peakCpu)}% CPU`
      : `${fmtDec.format(p.cpuPct || 0)}% CPU`;
    items.push({
      severity: "warn",
      tag: `${cpuLabel} · ${fmtInt.format(p.rssMB)}\u00a0МБ`,
      title: `Тяжёлый процесс: ${p.name}`,
      desc: `Можно без закрытия перевести на ${eCoresCnt} E-ядер (taskpolicy -b), чтобы освободить P-ядра и снизить нагрев.`,
      actionLabel: "На E-ядра",
      onClick: async () => {
        state.stickyFlaggedProcs.delete(p.pid);
        const res = await rpc("setProcessPowerMode", { pid: p.pid, mode: "ecore" });
        if (res?.data) renderSnapshot(res.data, { forceLists: true });
        showToast(res?.message || "Переведён на E-ядра", res?.ok ? "ok" : "err");
      },
    });
  }

  const recAgents = agents.filter((a) => a.enabled && a.recommendedDisable);
  const badge = document.getElementById("nav-bloat-count");
  if (badge) {
    badge.textContent = String(recAgents.length);
    badge.hidden = recAgents.length === 0;
  }
  if (recAgents.length > 0) {
    items.push({
      severity: "warn",
      tag: `${recAgents.length} агентов`,
      title: "Лишняя автозагрузка в фоне",
      desc: "Найдены сервисы (Adobe, CCleaner, апдейтеры), которые можно безопасно выгрузить с бэкапом.",
      actionLabel: "Очистить",
      onClick: () => switchView("startup"),
    });
  }

  if (net.awdlUp) {
    items.push({
      severity: "neutral",
      tag: "awdl0 активен",
      title: "AirDrop/Handoff может давать скачки пинга",
      desc: "На время игр или Moonlight отключите awdl0 в разделе «Сеть, ядро и сон».",
      actionLabel: "Настроить",
      onClick: () => switchView("network"),
    });
  }

  if ((gpu.utilPct || 0) >= 25 && !wpProc) {
    items.push({
      severity: "warn",
      tag: `GPU ${gpu.utilPct}%`,
      title: `Повышенная загрузка GPU${gpu.cores ? ` (${gpu.cores} ядер)` : ""}`,
      desc: `В работе ${fmtInt.format(gpu.inUseMB)}\u00a0МБ графической памяти.`,
      actionLabel: "Процессы",
      onClick: () => switchView("startup"),
    });
  }

  if (items.length === 0) {
    host.innerHTML = `<div class="empty-cell">Критичных узких мест не обнаружено. Система работает в спокойном режиме.</div>`;
    return;
  }

  host.innerHTML = "";
  for (const it of items) {
    const row = document.createElement("div");
    row.className = "finding-row";
    row.innerHTML = `
      <div class="finding-body">
        <div class="finding-title-line">
          <span class="row-title">${esc(it.title)}</span>
          <span class="status-tag status-${it.severity} mono">${esc(it.tag)}</span>
        </div>
        <p class="row-desc">${esc(it.desc)}</p>
      </div>
      <button type="button" class="btn btn-secondary btn-sm">${esc(it.actionLabel)}</button>
    `;
    row.querySelector("button").addEventListener("click", it.onClick);
    host.appendChild(row);
  }
}

function renderDisplayAndAudio(disp, ui, audio, mouse = {}) {
  const badge = document.getElementById("disp-current-badge");
  if (badge && disp.width) {
    badge.textContent = `${disp.width}×${disp.height} HiDPI (${disp.pixelWidth}×${disp.pixelHeight}) @ ${Math.round(disp.refreshRate || 60)}\u00a0Гц`;
  }
  const hzBadge = document.getElementById("disp-hz-badge");
  if (hzBadge) {
    const maxHz = Math.round(disp.maxRefreshRate || disp.refreshRate || 60);
    hzBadge.textContent = maxHz >= 120 ? `ProMotion ${maxHz}\u00a0Гц (DCP)` : `${maxHz}\u00a0Гц (DCP Lock)`;
  }

  const sel = document.getElementById("select-display-mode");
  if (sel && Array.isArray(disp.modes) && disp.modes.length > 0 && document.activeElement !== sel) {
    sel.innerHTML = "";
    for (const m of disp.modes) {
      const opt = document.createElement("option");
      opt.value = `${m.width}x${m.height}x${m.pixelWidth}x${m.pixelHeight}`;
      opt.textContent = `${m.width}×${m.height}${m.isInteger2x ? " (1:1 нативный Retina)" : ` (буфер ${m.pixelWidth}×${m.pixelHeight})`}`;
      if (m.isCurrent) opt.selected = true;
      sel.appendChild(opt);
    }
  }

  const swDither = document.getElementById("sw-dither");
  const lblDither = document.getElementById("lbl-dither");
  const ditherBadge = document.getElementById("dither-ioreg-badge");
  const ditherTestState = document.getElementById("dither-test-state");
  const ditherOn = Boolean(disp.ditherEnabled);
  const ditherCnt = disp.ditherControllers || 2;
  if (swDither) swDither.checked = ditherOn;
  if (lblDither) lblDither.textContent = ditherOn ? "FRC вкл" : "FRC выкл";
  if (ditherBadge) {
    ditherBadge.textContent = ditherOn
      ? `IORegistry: Yes (${ditherCnt})`
      : `FRC выключен · No (${ditherCnt})`;
    ditherBadge.className = `status-tag mono ${ditherOn ? "status-neutral" : "status-ok"}`;
  }
  if (ditherTestState) {
    ditherTestState.textContent = ditherOn ? "enableDither = Yes" : "enableDither = No";
    ditherTestState.className = `status-tag mono ${ditherOn ? "status-neutral" : "status-ok"}`;
  }

  const swHud = document.getElementById("sw-metal-hud");
  if (swHud) swHud.checked = Boolean(disp.metalHudEnabled);

  const setCheck = (id, val) => {
    const el = document.getElementById(id);
    if (el) el.checked = Boolean(val);
  };
  setCheck("sw-fast-dock", ui.fastDock);
  setCheck("sw-fast-windows", ui.fastWindows);
  setCheck("sw-fast-kb", ui.fastKeyboard);
  setCheck("sw-crisp-fonts", ui.crispFonts);

  // CoreAudio HFP Guard
  setCheck("sw-hfp-guard", audio.hfpGuardEnabled);
  const outSpan = document.getElementById("audio-cur-out");
  if (outSpan) outSpan.textContent = audio.currentOutput || "-";
  const btBadge = document.getElementById("audio-bt-badge");
  if (btBadge) {
    if (audio.currentInputIsBluetooth) {
      btBadge.textContent = "HFP активен (8 кГц)";
      btBadge.className = "status-tag status-danger";
    } else if (audio.hfpGuardEnabled) {
      btBadge.textContent = "Защита активна";
      btBadge.className = "status-tag status-ok";
    } else {
      btBadge.textContent = audio.currentInput || "Встроенный";
      btBadge.className = "status-tag status-neutral";
    }
  }
  const selIn = document.getElementById("select-audio-in");
  if (selIn && Array.isArray(audio.inputs) && document.activeElement !== selIn) {
    selIn.innerHTML = "";
    for (const dev of audio.inputs) {
      const opt = document.createElement("option");
      opt.value = String(dev.id);
      opt.textContent = `${dev.name}${dev.isBluetooth ? " (Bluetooth)" : dev.isBuiltIn ? " (встроенный)" : ""}`;
      if (dev.isCurrent) opt.selected = true;
      selIn.appendChild(opt);
    }
  }

  // Mouse settings
  setCheck("sw-mouse-linear", mouse.linearMouse);
  setCheck("sw-natural-scroll", mouse.naturalScroll !== false);
  const mRange = document.getElementById("range-mouse-scale");
  const mOut = document.getElementById("out-mouse-scale");
  if (mRange && document.activeElement !== mRange && typeof mouse.mouseScaling === "number") {
    mRange.value = String(mouse.mouseScaling);
    if (mOut) mOut.textContent = fmtDec.format(mouse.mouseScaling);
  }
}

function renderAppleDaemons(daemons) {
  const host = document.getElementById("apple-daemons-list");
  if (!host || !Array.isArray(daemons)) return;
  host.innerHTML = daemons
    .map((d) => {
      const cls = !d.running ? "status-neutral" : d.throttled ? "status-ok" : d.cpuPct > 5 ? "status-warn" : "status-neutral";
      const lbl = !d.running ? "Не запущен" : d.throttled ? "На E-ядрах" : `${fmtDec.format(d.cpuPct)}% CPU · ${fmtInt.format(d.rssMB)}\u00a0МБ`;
      return `
        <div class="action-row">
          <div class="action-info">
            <span class="row-title mono">${esc(d.name)}</span>
            <p class="row-desc">${esc(d.desc)}</p>
          </div>
          <span class="status-tag ${cls} mono">${esc(lbl)}</span>
        </div>`;
    })
    .join("");
}

function renderSwapAndEco(mem, guiApps, auto) {
  const setTxt = (id, txt) => {
    const el = document.getElementById(id);
    if (el) el.textContent = txt;
  };
  setTxt("swp-used", `${fmtInt.format(mem.swapUsedMB || 0)} / ${fmtInt.format(mem.swapTotalMB || 0)}\u00a0МБ`);
  setTxt("swp-rate", `${fmtDec.format(mem.swapWriteMBs || 0)}\u00a0МБ/с`);
  setTxt("swp-ratio", `×${fmtDec.format(mem.compressorRatio || 1)}`);
  setTxt("swp-mode", `mode ${mem.compressorMode ?? 4}`);
  setTxt("swp-bootargs-badge", `boot-args: ${mem.bootArgs ? mem.bootArgs : "(пусто)"}`);

  const chips = document.getElementById("swap-files-chips");
  if (chips) {
    const files = mem.swapFiles || [];
    if (files.length === 0) {
      chips.innerHTML = `<span class="status-tag status-ok">Своп-файлов на диске нет</span>`;
    } else {
      chips.innerHTML = files
        .map((f) => `<span class="mono-badge" translate="no">${esc(f.name)} (${fmtInt.format(f.sizeMB)}\u00a0МБ)</span>`)
        .join("");
    }
  }

  // Smart Eco GUI Apps grid
  const ecoHost = document.getElementById("eco-apps-grid");
  if (ecoHost && Array.isArray(guiApps)) {
    if (guiApps.length === 0) {
      ecoHost.innerHTML = `<div class="empty-cell">Нет сторонних открытых оконных приложений.</div>`;
    } else {
      ecoHost.innerHTML = "";
      for (const app of guiApps) {
        const div = document.createElement("div");
        div.className = "eco-item";
        const sub = app.paused
          ? "На паузе (0% GPU/CPU)"
          : app.ecore
          ? "На E-ядрах (фон)"
          : app.isWallpaper
          ? "Авто-пауза при перекрытии"
          : app.smartEco
          ? "Eco активен (в фокусе)"
          : "Обычный режим";
        const safeId = `eco-sw-${app.pid}`;
        div.innerHTML = `
          <div class="eco-item-meta">
            <label for="${safeId}" class="eco-item-name">${esc(app.name)}</label>
            <span class="eco-item-sub">${esc(sub)}</span>
          </div>
          <input id="${safeId}" type="checkbox" switch class="ui-switch" ${app.smartEco ? "checked" : ""}>
        `;
        div.querySelector("input").addEventListener("change", async (e) => {
          const targetName = app.isWallpaper ? "Dynamic Wallpaper" : app.name;
          const res = await rpc("setSmartEcoApp", { appName: targetName, enabled: e.currentTarget.checked });
          if (res?.data) renderSnapshot(res.data);
          showToast(res?.message || "Eco обновлён", res?.ok ? "ok" : "err");
        });
        ecoHost.appendChild(div);
      }
    }
  }

  const btnUnfreeze = document.getElementById("btn-unfreeze-all");
  if (btnUnfreeze) {
    const count = (auto.frozenCount || 0) + (auto.eCoreCount || 0);
    btnUnfreeze.textContent = count > 0 ? `Разморозить все (${count})` : "Разморозить все";
    btnUnfreeze.disabled = count === 0;
  }
}

function renderProcesses(procs, force = false) {
  const tbody = document.getElementById("proc-tbody");
  if (!tbody) return;
  if (!force && state.procHoverLock && tbody.querySelector("tr td:nth-child(2)")) {
    state.procPendingRender = true;
    return;
  }
  state.procPendingRender = false;
  const sorted = [...procs].sort((a, b) => (state.procSort === "cpu" ? b.cpuPct - a.cpuPct : b.rssMB - a.rssMB));

  if (sorted.length === 0) {
    tbody.innerHTML = `<tr><td colspan="5" class="empty-cell">Нет данных о процессах.</td></tr>`;
    return;
  }

  tbody.innerHTML = "";
  for (const p of sorted.slice(0, 24)) {
    const tr = document.createElement("tr");
    if (p.flagged && p.powerMode === "normal") tr.className = "row-flagged";
    const isEcore = p.powerMode === "ecore";
    const isFrozen = p.powerMode === "freeze";

    tr.innerHTML = `
      <td>
        <span class="proc-name">${esc(p.name)} ${isFrozen ? `<span class="status-tag status-warn">Пауза</span>` : isEcore ? `<span class="status-tag status-ok">E-ядра</span>` : ""}</span>
        <span class="proc-path mono" title="${esc(p.path)}">${esc(p.path)}</span>
      </td>
      <td class="num-col mono">${p.pid}</td>
      <td class="num-col mono">${fmtInt.format(p.rssMB)}\u00a0МБ</td>
      <td class="num-col mono">${fmtDec.format(p.cpuPct)}%</td>
      <td class="act-col">
        ${
          p.canQuit
            ? `<div class="proc-actions">
                <button type="button" class="btn ${isEcore ? "btn-eco-on" : "btn-ghost"} btn-sm" data-pmode="${isEcore ? "normal" : "ecore"}" title="Перенести на энергоэффективные E-ядра (taskpolicy -b)">E-ядра</button>
                <button type="button" class="btn ${isFrozen ? "btn-frozen-on" : "btn-ghost"} btn-sm" data-pmode="${isFrozen ? "normal" : "freeze"}" title="Заморозить/возобновить без закрытия окон (SIGSTOP)">${isFrozen ? "Старт" : "Пауза"}</button>
                <button type="button" class="btn btn-secondary btn-sm" data-quit="1">Закрыть</button>
              </div>`
            : `<span class="status-tag status-neutral">Система</span>`
        }
      </td>
    `;

    tr.querySelectorAll("[data-pmode]").forEach((btn) => {
      btn.addEventListener("click", async () => {
        const mode = btn.dataset.pmode;
        const res = await rpc("setProcessPowerMode", { pid: p.pid, mode });
        if (res?.data) renderSnapshot(res.data, { forceLists: true });
        showToast(res?.message || "Режим процесса обновлён", res?.ok ? "ok" : "err");
      });
    });
    const quitBtn = tr.querySelector("[data-quit]");
    if (quitBtn) {
      quitBtn.addEventListener("click", () => handleQuitProcess(p.pid, p.name, false));
    }
    tbody.appendChild(tr);
  }
}

function renderStartup(startup) {
  const agents = startup.agents || [];
  const recEnabled = agents.filter((a) => a.enabled && a.recommendedDisable);
  const recCountEl = document.getElementById("rec-count");
  if (recCountEl) recCountEl.textContent = String(recEnabled.length);
  const btnRec = document.getElementById("btn-disable-recommended");
  if (btnRec) btnRec.disabled = recEnabled.length === 0;

  const q = state.agentQuery.trim().toLowerCase();
  const filtered = agents.filter((a) => {
    if (state.agentFilter === "recommended" && !(a.enabled && a.recommendedDisable)) return false;
    if (state.agentFilter === "disabled" && a.enabled) return false;
    if (q && !a.label.toLowerCase().includes(q) && !a.category.toLowerCase().includes(q)) return false;
    return true;
  });

  const list = document.getElementById("agents-list");
  if (list) {
    if (filtered.length === 0) {
      const msg =
        state.agentFilter === "recommended"
          ? "Рекомендуемых к отключению агентов не осталось. Переключите фильтр на «Все» или «Отключённые»."
          : state.agentFilter === "disabled"
          ? "Пока нет отключённых через MachTune агентов."
          : "По вашему запросу агенты не найдены.";
      list.innerHTML = `<div class="empty-cell">${msg}</div>`;
    } else {
      list.innerHTML = "";
      for (const a of filtered) {
        const row = document.createElement("div");
        row.className = "action-row";
        const statusCls = !a.enabled ? "status-neutral" : a.running ? "status-ok" : "status-warn";
        const statusText = !a.enabled ? "Отключён (бэкап)" : a.running ? "Запущен" : "В автозагрузке";
        const scopeLabel =
          a.scope === "user-agent" ? "User Agent" : a.scope === "system-agent" ? "System Agent (sudo)" : "System Daemon (sudo)";

        row.innerHTML = `
          <div class="action-info">
            <div class="finding-title-line">
              <span class="row-title mono">${esc(a.label)}</span>
              <span class="status-tag ${statusCls}">${statusText}</span>
              <span class="status-tag status-neutral">${esc(a.category)}</span>
            </div>
            <p class="row-desc">${esc(a.note)} (${scopeLabel})</p>
          </div>
          <button type="button" class="btn ${a.enabled ? "btn-secondary" : "btn-primary"} btn-sm">
            ${a.enabled ? "Отключить" : "Вернуть"}
          </button>
        `;
        row.querySelector("button").addEventListener("click", (e) => handleToggleAgent(a, e.currentTarget));
        list.appendChild(row);
      }
    }
  }

  const sysextEl = document.getElementById("sysext-list");
  if (sysextEl) {
    const exts = startup.systemExtensions || [];
    sysextEl.innerHTML = exts.length
      ? exts
          .map(
            (x) => `
          <div class="action-row">
            <div class="action-info">
              <span class="row-title">${esc(x.name)}</span>
              <p class="row-desc mono">${esc(x.bundleID)}</p>
            </div>
            <span class="status-tag status-ok">Активно</span>
          </div>`
          )
          .join("")
      : `<div class="empty-cell">Сторонних System Extensions не обнаружено.</div>`;
  }

  const kextEl = document.getElementById("kext-list");
  if (kextEl) {
    const kexts = startup.kexts || [];
    if (!kexts.length) {
      kextEl.innerHTML = `<div class="empty-cell">В /Library/Extensions нет сторонних .kext.</div>`;
    } else {
      kextEl.innerHTML = "";
      for (const k of kexts) {
        const row = document.createElement("div");
        row.className = "action-row";
        row.innerHTML = `
          <div class="action-info">
            <span class="row-title mono">${esc(k.name)}</span>
            <p class="row-desc">${k.quarantined ? "Убран в резервную папку MachTune" : "Не загружен на ARM64 (легаси-файл)"}</p>
          </div>
          <button type="button" class="btn btn-secondary btn-sm">${k.quarantined ? "Вернуть" : "В карантин"}</button>
        `;
        row.querySelector("button").addEventListener("click", (e) => handleToggleKext(k, e.currentTarget));
        kextEl.appendChild(row);
      }
    }
  }
}

function renderNetworkPowerKernel(net, ksys, pm, batt, caff, hw, wifiRadio = {}, ports = null) {
  // Wi-Fi CoreWLAN Radio Diagnostics
  const wfDesc = document.getElementById("wifi-phy-desc");
  const wfQual = document.getElementById("wifi-quality-badge");
  if (wfDesc) {
    wfDesc.textContent = wifiRadio.connected
      ? `${wifiRadio.interface || "en0"} · ${wifiRadio.phyMode || "Wi-Fi"} (${wifiRadio.band || "-"})`
      : "Wi-Fi интерфейс не подключён к точке доступа";
  }
  if (wfQual) {
    const q = wifiRadio.quality || "Нет Wi-Fi";
    wfQual.textContent = q;
    wfQual.className = `status-tag ${q.includes("Отлично") ? "status-ok" : q.includes("Хороший") ? "status-neutral" : "status-warn"}`;
  }
  const setWf = (id, v) => { const el = document.getElementById(id); if (el) el.textContent = v; };
  setWf("wf-rssi", wifiRadio.connected ? `${wifiRadio.rssi} / ${wifiRadio.noise}\u00a0дБм` : "-");
  setWf("wf-snr", wifiRadio.connected ? `${wifiRadio.snr}\u00a0дБ` : "-");
  setWf("wf-chan", wifiRadio.connected ? `#${wifiRadio.channel} (${wifiRadio.widthMHz}\u00a0МГц)` : "-");
  setWf("wf-tx", wifiRadio.connected ? `${fmtInt.format(wifiRadio.txRateMbps || 0)}\u00a0Мбит/с` : "-");

  // Listening TCP Ports
  if (Array.isArray(ports)) {
    const pBadge = document.getElementById("ports-count-badge");
    if (pBadge) pBadge.textContent = String(ports.length);
    const pHost = document.getElementById("ports-list");
    if (pHost) {
      if (ports.length === 0) {
        pHost.innerHTML = `<div class="empty-cell">Нет открытых локальных TCP-портов.</div>`;
      } else {
        pHost.innerHTML = "";
        for (const pt of ports) {
          const row = document.createElement("div");
          row.className = "action-row";
          row.innerHTML = `
            <div class="action-info">
              <div class="finding-title-line">
                <span class="mono-badge" translate="no">:${pt.port}</span>
                <span class="row-title">${esc(pt.name)}</span>
              </div>
              <p class="row-desc mono">${esc(pt.endpoint)} · PID ${pt.pid}</p>
            </div>
            ${pt.canKill ? `<button type="button" class="btn btn-secondary btn-sm">Освободить</button>` : `<span class="status-tag status-neutral">Система</span>`}
          `;
          const kBtn = row.querySelector("button");
          if (kBtn) {
            kBtn.addEventListener("click", () => handleQuitProcess(pt.pid, `${pt.name} (:${pt.port})`, false));
          }
          pHost.appendChild(row);
        }
      }
    }
  }
  const badge = document.getElementById("awdl-badge");
  if (badge) {
    badge.textContent = net.awdlUp ? "awdl0: АКТИВЕН" : "awdl0: ВЫКЛЮЧЕН";
    badge.className = `status-tag mono ${net.awdlUp ? "status-warn" : "status-ok"}`;
  }
  const swAwdl = document.getElementById("sw-awdl");
  if (swAwdl) swAwdl.checked = Boolean(net.awdlUp);

  const pingInput = document.getElementById("input-ping-host");
  if (pingInput && net.router && document.activeElement !== pingInput && pingInput.value === "192.168.1.1") {
    pingInput.value = net.router;
  }

  // DNS & VPN utun summary
  const dnsSum = document.getElementById("dns-current-summary");
  if (dnsSum) {
    const curDns = Array.isArray(net.wifiDns) && net.wifiDns.length ? net.wifiDns.join(", ") : "Авто (DHCP)";
    dnsSum.textContent = `Wi-Fi DNS: ${curDns} · Резолверов scutil: ${net.resolverCount ?? "-"}`;
  }
  const utunHost = document.getElementById("utun-list");
  if (utunHost) {
    const tunnels = net.tunnels || [];
    utunHost.innerHTML = tunnels.length
      ? tunnels.map((t) => `<span class="mono-badge" translate="no">${esc(t.name)} (${esc(t.addr)})</span>`).join("")
      : `<span class="status-tag status-neutral">Активных VPN-туннелей нет</span>`;
  }

  // Wattmeter & Caffeinate & Low Power Mode
  const wBattLabel = document.getElementById("w-batt-label");
  if (wBattLabel) {
    wBattLabel.textContent = batt.present ? `Батарея (${batt.currentPct}%)` : "Батарея";
  }
  const wBatt = document.getElementById("w-batt");
  if (wBatt) {
    const bw = batt.battWatts || 0;
    const sign = bw > 0.1 ? "+" : bw < -0.1 ? "-" : "";
    wBatt.textContent = batt.present ? `${sign}${fmtDec.format(Math.abs(bw))}\u00a0Вт` : "-";
  }
  const wAd = document.getElementById("w-adapter");
  if (wAd) wAd.textContent = batt.externalConnected ? `${fmtDec.format(batt.adapterWatts || 0)}\u00a0Вт` : "От батареи";
  const wTmp = document.getElementById("w-temp");
  if (wTmp) wTmp.textContent = batt.present ? `${fmtDec.format(batt.tempC || 0)}°C` : "-";

  const caffBadge = document.getElementById("caff-status-badge");
  if (caffBadge) {
    if (caff.active) {
      caffBadge.textContent = caff.indefinite ? "Не засыпает (∞)" : `Не засыпает (${caff.remainingMin}\u00a0мин)`;
      caffBadge.className = "status-tag status-ok mono";
    } else {
      caffBadge.textContent = "Сон обычный";
      caffBadge.className = "status-tag status-neutral";
    }
  }
  const swLpm = document.getElementById("sw-lpm");
  if (swLpm) swLpm.checked = Boolean(pm.lowpowermode);

  // Kernel batch form (skip while focused)
  const form = document.getElementById("kernel-form");
  if (!form || form.contains(document.activeElement)) return;

  const maxSafe = Math.max(2048, (hw.ramGB || 8) * 1024 - 1536);
  const range = document.getElementById("range-gpu-wired");
  if (range) {
    range.max = String(maxSafe);
    range.value = String(ksys.gpuWiredLimitMB || 0);
    updateGpuRangeLabel(Number(range.value));
  }
  const swLowpri = document.getElementById("sw-lowpri");
  if (swLowpri) swLowpri.checked = ksys.lowpriThrottle === false;

  const selBuf = document.getElementById("select-tcp-buf");
  if (selBuf) {
    const val = String(ksys.tcpAutoRcvBufMax || 4194304);
    if ([...selBuf.options].some((o) => o.value === val)) selBuf.value = val;
  }
  const selDack = document.getElementById("select-dack");
  if (selDack) selDack.value = String(ksys.tcpDelayedAck ?? 3);

  const swPn = document.getElementById("sw-powernap");
  if (swPn) swPn.checked = pm.powernap === false && pm.tcpkeepalive === false;

  const swHib = document.getElementById("sw-hib");
  if (swHib) swHib.checked = pm.hibernatemode === 0;
}

function renderStorageAndSpotlight(storage) {
  const cacheHost = document.getElementById("cache-list");
  if (cacheHost && Array.isArray(storage.caches)) {
    cacheHost.innerHTML = "";
    for (const c of storage.caches) {
      const row = document.createElement("div");
      row.className = "action-row cache-row";
      const checked = state.selectedCaches.has(c.id);
      row.innerHTML = `
        <label class="cache-check-label">
          <input type="checkbox" ${checked ? "checked" : ""} data-cache-id="${esc(c.id)}">
          <div class="action-info">
            <span class="row-title">${esc(c.name)}</span>
            <p class="row-desc">${esc(c.note)}</p>
          </div>
        </label>
        <span class="mono-badge">${fmtDec.format(c.sizeMB)}\u00a0МБ</span>
      `;
      row.querySelector("input").addEventListener("change", (e) => {
        if (e.currentTarget.checked) state.selectedCaches.add(c.id);
        else state.selectedCaches.delete(c.id);
      });
      cacheHost.appendChild(row);
    }
  }

  const snapDesc = document.getElementById("snap-count-desc");
  if (snapDesc) {
    const cnt = storage.snapshotsCount || 0;
    snapDesc.textContent = cnt > 0 ? `Найдено локальных снимков: ${cnt}` : "Локальных снимков Time Machine на диске нет.";
  }

  const swSpot = document.getElementById("sw-spotlight-global");
  if (swSpot) swSpot.checked = Boolean(storage.spotlightEnabled);

  const fHost = document.getElementById("spotlight-folders-list");
  if (fHost && Array.isArray(storage.spotlightFolders)) {
    fHost.innerHTML = "";
    for (const f of storage.spotlightFolders) {
      const row = document.createElement("div");
      row.className = "control-row";
      const swId = `spot-${f.name}`;
      row.innerHTML = `
        <div class="control-meta">
          <label for="${swId}" class="row-title">Исключить <code translate="no">~/${esc(f.name)}</code></label>
          <p class="row-desc">${f.excluded ? "Исключена через .metadata_never_index" : "Индексируется Spotlight"}</p>
        </div>
        <input id="${swId}" type="checkbox" switch class="ui-switch" ${f.excluded ? "checked" : ""}>
      `;
      row.querySelector("input").addEventListener("change", async (e) => {
        const res = await rpc("toggleSpotlightFolder", { path: f.path, exclude: e.currentTarget.checked });
        if (res?.data) renderSnapshot(res.data);
        showToast(res?.message || "Spotlight обновлён", res?.ok ? "ok" : "err");
      });
      fHost.appendChild(row);
    }
  }

  // Heavy Folders (LLM models, PlayCover, Archives: inspect only)
  const hfWrap = document.getElementById("heavy-folders-wrap");
  const hfList = document.getElementById("heavy-folders-list");
  const heavy = storage.heavyFolders || [];
  if (hfWrap && hfList) {
    hfWrap.hidden = heavy.length === 0;
    hfList.innerHTML = "";
    for (const h of heavy) {
      const row = document.createElement("div");
      row.className = "action-row cache-row";
      const szText = h.sizeMB >= 1024 ? `${fmtDec.format(h.sizeMB / 1024)}\u00a0ГБ` : `${fmtDec.format(h.sizeMB)}\u00a0МБ`;
      row.innerHTML = `
        <div class="action-info">
          <span class="row-title">${esc(h.name)}</span>
          <p class="row-desc">${esc(h.note)}</p>
        </div>
        <div class="control-inline">
          <span class="mono-badge">${szText}</span>
          <button type="button" class="btn btn-ghost btn-sm">В Finder</button>
        </div>
      `;
      row.querySelector("button").addEventListener("click", () => rpc("revealPathInFinder", { path: h.path }));
      hfList.appendChild(row);
    }
  }
}

function renderThermalAndSmart(therm = {}, smart = null) {
  const setT = (id, v) => { const el = document.getElementById(id); if (el) el.textContent = v; };
  setT("t-soc-max", (therm.socMaxC || 0) > 10 ? `${fmtDec.format(therm.socMaxC)}°C` : "-");
  setT("t-nand", (therm.nandC || 0) > 10 ? `${fmtDec.format(therm.nandC)}°C` : "-");
  setT("t-batt", (therm.batteryC || 0) > 10 ? `${fmtDec.format(therm.batteryC)}°C` : "-");
  setT("t-case", (therm.caseC || 0) > 10 ? `${fmtDec.format(therm.caseC)}°C` : "-");
  setT("t-sensor-count", `${therm.sensorCount || 0} датч.`);

  const tBadge = document.getElementById("therm-state-badge");
  if (tBadge) {
    tBadge.textContent = therm.thermalLabel || "Норма";
    const st = therm.thermalState || "nominal";
    tBadge.className = `status-tag ${st === "critical" ? "status-danger" : st === "serious" || st === "fair" ? "status-warn" : "status-ok"}`;
  }

  const sList = document.getElementById("thermal-sensors-list");
  if (sList && Array.isArray(therm.sensors)) {
    sList.innerHTML = therm.sensors
      .map(
        (s) => `
        <div class="dns-bench-row">
          <span>${esc(s.name)} <code translate="no">${esc(s.group)}</code></span>
          <span class="mono-badge">${fmtDec.format(s.tempC)}°C</span>
        </div>`
      )
      .join("");
  }

  if (smart && smart.valid) {
    const smBadge = document.getElementById("smart-health-badge");
    if (smBadge) {
      smBadge.textContent = `Ресурс ${smart.healthRemainingPct}%`;
      smBadge.className = `status-tag mono ${smart.percentageUsed >= 50 ? "status-warn" : "status-ok"}`;
    }
    const smDl = document.getElementById("smart-specs");
    if (smDl) {
      const rows = [
        ["Износ NAND / Остаток", `${smart.percentageUsed}% износа (${smart.healthRemainingPct}% ресурса)`],
        ["Доступный резерв (Spare)", `${smart.availableSparePct}% (порог ${smart.availableSpareThresholdPct}%)`],
        ["Всего записано / прочитано", `${fmtDec.format(smart.tbWritten)}\u00a0ТБ / ${fmtDec.format(smart.tbRead)}\u00a0ТБ`],
        ["Температура контроллера SSD", `${fmtDec.format(smart.temperatureC)}°C`],
        ["Наработка / Циклы питания", `${fmtInt.format(smart.powerOnHours)}\u00a0ч · ${fmtInt.format(smart.powerCycles)} циклов`],
        ["Ошибки медиа / Аварийные выкл.", `${smart.mediaErrors} ошибок · ${smart.unsafeShutdowns} выкл.`],
      ];
      smDl.innerHTML = rows
        .map(([k, v]) => `<div class="spec-row"><dt>${esc(k)}</dt><dd class="mono">${esc(v)}</dd></div>`)
        .join("");
    }
  }
}

function renderHardwareSecurity(hw, gpu, batt, disk) {
  const specs = document.getElementById("hw-specs");
  if (specs) {
    const rows = [
      ["Модель", hw.model || "-"],
      ["Процессор", `${hw.chip || "Apple Silicon"} (${hw.pCores || 4}P + ${hw.eCores || 4}E)`],
      ["Графика", `${gpu.cores || "?"} ядер Metal (${gpu.model || "AGX"})`],
      ["Единая память", `${hw.ramGB || 8}\u00a0ГБ LPDDR5`],
      ["Накопитель", `${hw.ssdModel || "Apple SSD"} (${fmtDec.format(disk.freeGB || 0)} / ${fmtDec.format(disk.totalGB || 0)}\u00a0ГБ)`],
      ["Операционная система", `macOS ${hw.osVersion || ""} (${hw.osBuild || ""})`],
      ["Батарея", batt.present ? `${batt.cycles} циклов, ${fmtDec.format(batt.healthPct)}% (${batt.rawMaxMah}/${batt.designMah}\u00a0мАч) · ${fmtDec.format(batt.tempC)}°C` : "Нет данных"],
    ];
    specs.innerHTML = rows
      .map(([k, v]) => `<div class="spec-row"><dt>${esc(k)}</dt><dd class="mono">${esc(v)}</dd></div>`)
      .join("");
  }

  const secHost = document.getElementById("sec-list");
  if (secHost && hw.security) {
    const s = hw.security;
    const rows = [
      { title: "System Integrity Protection (SIP)", ok: s.sipEnabled, label: s.sipEnabled ? "Включён" : "Отключён", desc: s.sipEnabled ? "Защита системных процессов активна." : "Отключён в Recovery. Скорости не добавляет; без yabai/отладки лучше включить обратно." },
      { title: "Signed System Volume (SSV)", ok: s.ssvEnabled, label: s.ssvEnabled ? "Включён" : "Отключён", desc: "Криптографическая печать системного раздела и встроенных kext." },
      { title: "Gatekeeper (spctl)", ok: s.gatekeeperEnabled, label: s.gatekeeperEnabled ? "Включён" : "Отключён", desc: s.gatekeeperEnabled ? "Проверка подписей новых программ активна." : "Проверка подписей отключена глобально." },
      { title: "Шифрование диска FileVault", ok: s.fileVaultOn, label: s.fileVaultOn ? "Включён" : "Выключен", desc: "Аппаратное AES-шифрование на Apple Silicon не снижает скорость SSD." },
    ];
    secHost.innerHTML = rows
      .map(
        (r) => `
        <div class="action-row">
          <div class="action-info">
            <span class="row-title">${esc(r.title)}</span>
            <p class="row-desc">${esc(r.desc)}</p>
          </div>
          <span class="status-tag ${r.ok ? "status-ok" : "status-warn"}">${esc(r.label)}</span>
        </div>`
      )
      .join("");
  }
}

function renderUpdater(upd = {}, author = {}) {
  const curVer = upd.currentVersion || author.version || "3.1.0";
  const bv = document.getElementById("brand-ver");
  if (bv) bv.textContent = curVer;
  const aboutVer = document.getElementById("about-ver-label");
  if (aboutVer) aboutVer.textContent = `MachTune v${curVer}`;

  const hasUpd = Boolean(upd.hasUpdate && upd.latestVersion);
  const navBadge = document.getElementById("nav-update-badge");
  const navKbd = document.getElementById("nav-log-kbd");
  if (navBadge) {
    navBadge.hidden = !hasUpd;
    navBadge.textContent = hasUpd ? `v${upd.latestVersion}` : "NEW";
  }
  if (navKbd) navKbd.hidden = hasUpd;

  const banner = document.getElementById("update-banner");
  if (banner) {
    banner.hidden = !hasUpd;
    if (hasUpd) {
      const bt = document.getElementById("update-banner-title");
      const bd = document.getElementById("update-banner-desc");
      if (bt) bt.textContent = `Доступна новая версия MachTune v${upd.latestVersion}`;
      const sizeStr = upd.assetSizeKB ? ` (${fmtInt.format(upd.assetSizeKB)}\u00a0КБ)` : "";
      if (bd) bd.textContent = `Текущая версия v${curVer}. Скачается с GitHub Releases${sizeStr} и перезапустится автоматически.`;
    }
  }

  const badge = document.getElementById("upd-status-badge");
  const meta = document.getElementById("upd-meta-desc");
  const installBtn = document.getElementById("btn-install-update");
  const notesBox = document.getElementById("upd-notes-box");

  const st = upd.status || "idle";
  if (badge) {
    if (st === "available") {
      badge.textContent = `Доступна v${upd.latestVersion}`;
      badge.className = "status-tag status-ok mono";
    } else if (st === "up_to_date") {
      badge.textContent = `Актуальная (v${curVer})`;
      badge.className = "status-tag status-ok mono";
    } else if (st === "installing") {
      badge.textContent = "Установка…";
      badge.className = "status-tag status-warn mono";
    } else if (st === "checking") {
      badge.textContent = "Проверка…";
      badge.className = "status-tag status-neutral mono";
    } else if (st === "error") {
      badge.textContent = "Ошибка сети";
      badge.className = "status-tag status-danger mono";
    } else {
      badge.textContent = `v${curVer}`;
      badge.className = "status-tag status-neutral mono";
    }
  }

  if (meta) {
    if (st === "error" && upd.error) {
      meta.textContent = upd.error;
    } else if (hasUpd) {
      const sz = upd.assetSizeKB ? `, архив ${fmtInt.format(upd.assetSizeKB)}\u00a0КБ` : "";
      meta.textContent = `Вышла версия v${upd.latestVersion} (у вас v${curVer}${sz}). Установка сама разморозит процессы и перезапустит MachTune.`;
    } else if (upd.checkedAt) {
      meta.textContent = `Последняя проверка: ${fmtTime.format(new Date(upd.checkedAt))}. Установлена актуальная версия с GitHub Releases.`;
    }
  }

  if (installBtn) {
    installBtn.hidden = !hasUpd;
    if (hasUpd && !installBtn.disabled) {
      installBtn.textContent = `Установить v${upd.latestVersion}`;
    }
  }

  if (notesBox) {
    notesBox.hidden = !hasUpd;
    if (hasUpd) {
      const rt = document.getElementById("upd-release-title");
      if (rt) rt.textContent = upd.releaseName || `MachTune v${upd.latestVersion}`;
      const pre = document.getElementById("upd-notes-pre");
      if (pre) pre.textContent = (upd.notes || "Описание изменений доступно на странице релиза.").trim();
      const openBtn = document.getElementById("btn-open-release-page");
      if (openBtn && upd.htmlUrl) openBtn.setAttribute("data-ext-url", upd.htmlUrl);
    }
  }
}

function renderAuditLog(entries) {
  const host = document.getElementById("audit-log-list");
  if (!host) return;
  if (!entries.length) {
    host.innerHTML = `<div class="empty-cell">Пока не выполнено ни одной операции. Изменения появятся здесь сразу после применения.</div>`;
    return;
  }
  host.innerHTML = entries
    .map((e) => {
      const timeStr = e.ts ? fmtTime.format(new Date(e.ts)) : "";
      return `
        <div class="log-row">
          <div class="log-head">
            <span class="log-action">${esc(e.action)}</span>
            <div>
              <span class="status-tag ${e.ok ? "status-ok" : "status-danger"}">${e.ok ? "OK" : "Ошибка"}</span>
              <span class="log-time mono">${esc(timeStr)}</span>
            </div>
          </div>
          <div class="log-cmd mono">${esc(e.command)}</div>
          ${e.output ? `<div class="row-desc">${esc(e.output)}</div>` : ""}
        </div>`;
    })
    .join("");
}

// ============================================================================
// Event Bindings
// ============================================================================
async function withButtonBusy(btn, busyText, fn) {
  if (!btn) return fn();
  const prevHTML = btn.innerHTML;
  btn.disabled = true;
  btn.textContent = busyText;
  try { return await fn(); } finally {
    btn.disabled = false;
    if (btn.textContent === busyText) {
      btn.innerHTML = prevHTML;
    }
  }
}

async function refreshSnapshot(heavy = true) {
  try {
    const res = await rpc("getSnapshot", { heavy });
    if (res?.ok && res.data) {
      document.getElementById("global-error").hidden = true;
      renderSnapshot(res.data);
    }
  } catch (err) {
    document.getElementById("global-error").hidden = false;
    document.getElementById("global-error-msg").textContent = String(err.message || err);
  }
}

document.getElementById("btn-refresh")?.addEventListener("click", (e) => {
  withButtonBusy(e.currentTarget, "Обновление…", () => refreshSnapshot(true));
});
document.getElementById("btn-retry-conn")?.addEventListener("click", () => refreshSnapshot(true));

// Presets (toggle Apply / Reset based on live system state)
document.querySelectorAll("[data-preset]").forEach((btn) => {
  btn.addEventListener("click", async () => {
    const preset = btn.dataset.preset;
    const isRevert = preset !== "stock_kernel" && btn.dataset.active === "1";
    const busyText = isRevert || preset === "stock_kernel" ? "Сброс…" : "Применение…";
    await withButtonBusy(btn, busyText, async () => {
      const res = await rpc(isRevert ? "revertPreset" : "applyPreset", { preset });
      btn.disabled = false;
      if (res?.data) renderSnapshot(res.data);
      showToast(res?.message || (isRevert ? "Профиль сброшен" : "Профиль применён"), res?.ok ? "ok" : "err");
    });
  });
});

// Overview Automation switches
document.getElementById("sw-wp-eco-quick")?.addEventListener("change", async (e) => {
  const res = await rpc("setSmartEcoApp", { appName: "Dynamic Wallpaper", enabled: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Eco обновлён", res?.ok ? "ok" : "err");
});
document.getElementById("sw-watchdog")?.addEventListener("change", async (e) => {
  const res = await rpc("setAutomation", { autoWatchdog: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Авто-режим обновлён", res?.ok ? "ok" : "err");
});
document.getElementById("sw-menubar")?.addEventListener("change", async (e) => {
  const res = await rpc("setAutomation", { menuBar: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Меню-бар обновлён", res?.ok ? "ok" : "err");
});

document.getElementById("sw-batt-auto")?.addEventListener("change", async (e) => {
  const res = await rpc("setAutomation", { batteryAutoProfile: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Авто-профиль батареи обновлён", res?.ok ? "ok" : "err");
});

document.getElementById("sw-launch-login")?.addEventListener("change", async (e) => {
  const res = await rpc("setLaunchAtLogin", { enabled: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Автозапуск обновлён", res?.ok ? "ok" : "err");
});

// Focus 8GB button
document.getElementById("btn-focus-8gb")?.addEventListener("click", async (e) => {
  const curActive = Boolean(state.snapshot?.focus8GB?.active);
  const btn = e.currentTarget;
  await withButtonBusy(btn, curActive ? "Разморозка…" : "Пауза фона…", async () => {
    const res = await rpc("toggleFocus8GB", { active: !curActive, runPurge: false });
    btn.disabled = false;
    if (res?.data) renderSnapshot(res.data, { forceLists: true });
    showToast(res?.message || "Игровой фокус обновлён", res?.ok ? "ok" : "err");
  });
});

// Auto-Watchdog Rule Builder
document.getElementById("btn-wd-pick-app")?.addEventListener("click", async () => {
  const res = await rpc("updateWatchdogRules", { pickApp: true });
  if (res?.data) renderSnapshot(res.data);
  if (res?.message) showToast(res.message, res?.ok ? "ok" : "err");
});

for (const [id, key] of [["chk-wd-wp", "pauseWallpaper"], ["chk-wd-focus", "freezeFocus"], ["chk-wd-hud", "metalHud"], ["chk-wd-caff", "caffeinate"]]) {
  document.getElementById(id)?.addEventListener("change", async (e) => {
    const res = await rpc("updateWatchdogRules", { [key]: e.currentTarget.checked });
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Правила обновлены", res?.ok ? "ok" : "err");
  });
}

// Mouse tuning & Quarantine removal
document.getElementById("sw-mouse-linear")?.addEventListener("change", async (e) => {
  const res = await rpc("setMouseTweaks", { linearMouse: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Настройка мыши применена", res?.ok ? "ok" : "err");
});

document.getElementById("sw-natural-scroll")?.addEventListener("change", async (e) => {
  const res = await rpc("setMouseTweaks", { naturalScroll: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Прокрутка обновлена", res?.ok ? "ok" : "err");
});

const mouseRangeEl = document.getElementById("range-mouse-scale");
mouseRangeEl?.addEventListener("input", (e) => {
  const out = document.getElementById("out-mouse-scale");
  if (out) out.textContent = fmtDec.format(Number(e.currentTarget.value));
});
mouseRangeEl?.addEventListener("change", async (e) => {
  const res = await rpc("setMouseTweaks", { mouseScaling: Number(e.currentTarget.value) });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Скорость мыши обновлена", res?.ok ? "ok" : "err");
});

document.getElementById("btn-remove-quarantine")?.addEventListener("click", async () => {
  const res = await rpc("removeAppQuarantine", {});
  if (res?.data) renderSnapshot(res.data);
  if (res?.message) showToast(res.message, res?.ok ? "ok" : "err");
});

// Throttle Apple Daemons
document.getElementById("btn-throttle-apple")?.addEventListener("click", async (e) => {
  await withButtonBusy(e.currentTarget, "Применение…", async () => {
    const res = await rpc("throttleAppleDaemons", {});
    if (res?.data) renderSnapshot(res.data, { forceLists: true });
    showToast(res?.message || "Службы приглушены", res?.ok ? "ok" : "err");
  });
});

// GitHub Releases Updater Controls
document.getElementById("btn-check-updates")?.addEventListener("click", async (e) => {
  await withButtonBusy(e.currentTarget, "Проверка…", async () => {
    const res = await rpc("checkUpdates", {});
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Проверка завершена", res?.ok ? "ok" : "err");
  });
});

async function handleInstallUpdate(triggerBtn) {
  const ver = state.snapshot?.updater?.latestVersion || "новую версию";
  const ok = await askConfirm({
    title: `Обновить MachTune до v${ver}?`,
    body: "Приложение скачает официальный архив из GitHub Releases (Tsifrokayf/MachTune), безопасно разморозит все фоновые процессы, заменит MachTune.app и перезапустится.",
    confirmLabel: "Скачать и обновить",
  });
  if (!ok) return;
  await withButtonBusy(triggerBtn, "Загрузка…", async () => {
    const res = await rpc("installUpdate", {});
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Обновление запущено", res?.ok ? "ok" : "err");
  });
}

document.getElementById("btn-install-update")?.addEventListener("click", (e) => handleInstallUpdate(e.currentTarget));
document.getElementById("btn-banner-install")?.addEventListener("click", (e) => handleInstallUpdate(e.currentTarget));
document.getElementById("btn-banner-details")?.addEventListener("click", () => switchView("log"));

// External Links (Author GitHub & CloudTips Donate)
document.querySelectorAll("[data-ext-url]").forEach((el) => {
  el.addEventListener("click", (e) => {
    const url = el.getAttribute("data-ext-url");
    if (!url) return;
    if (window.webkit?.messageHandlers?.machTune) {
      e.preventDefault();
      rpc("openExternalURL", { url }).catch(() => {});
    } else if (el.tagName === "BUTTON") {
      window.open(url, "_blank", "noopener,noreferrer");
    } else {
      el.setAttribute("target", "_blank");
      el.setAttribute("rel", "noopener noreferrer");
    }
  });
});

// Display, Metal HUD, UI & Audio
document.getElementById("btn-apply-display")?.addEventListener("click", async (e) => {
  const parts = (document.getElementById("select-display-mode")?.value || "").split("x").map(Number);
  if (parts.length !== 4 || parts.some(Number.isNaN)) return;
  await withButtonBusy(e.currentTarget, "Переключение…", async () => {
    const res = await rpc("setDisplayMode", { width: parts[0], height: parts[1], pixelWidth: parts[2], pixelHeight: parts[3] });
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Режим экрана обновлён", res?.ok ? "ok" : "err");
  });
});

document.getElementById("sw-dither")?.addEventListener("change", async (e) => {
  const res = await rpc("setDithering", { enabled: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Дизеринг обновлён", res?.ok ? "ok" : "err");
});

document.getElementById("btn-toggle-dither-test")?.addEventListener("click", async () => {
  const cur = Boolean(state.snapshot?.display?.ditherEnabled);
  const res = await rpc("setDithering", { enabled: !cur });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Дизеринг обновлён", res?.ok ? "ok" : "err");
});

document.getElementById("sw-metal-hud")?.addEventListener("change", async (e) => {
  const res = await rpc("setMetalHud", { enabled: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Metal HUD обновлён", res?.ok ? "ok" : "err");
});

for (const [id, key] of [["sw-fast-dock", "fastDock"], ["sw-fast-windows", "fastWindows"], ["sw-fast-kb", "fastKeyboard"], ["sw-crisp-fonts", "crispFonts"]]) {
  document.getElementById(id)?.addEventListener("change", async (e) => {
    const res = await rpc("setUiTweaks", { [key]: e.currentTarget.checked });
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Настройка применена", res?.ok ? "ok" : "err");
  });
}

document.getElementById("sw-hfp-guard")?.addEventListener("change", async (e) => {
  const res = await rpc("setAutomation", { hfpGuard: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Защита Bluetooth обновлена", res?.ok ? "ok" : "err");
});

document.getElementById("select-audio-in")?.addEventListener("change", async (e) => {
  const res = await rpc("setAudioInput", { deviceId: Number(e.currentTarget.value) });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Микрофон переключён", res?.ok ? "ok" : "err");
});

// Swap purge & expert vm_compressor
document.getElementById("btn-run-purge")?.addEventListener("click", async (e) => {
  await withButtonBusy(e.currentTarget, "Очистка ОЗУ…", async () => {
    const res = await rpc("runPurge", {});
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "purge выполнен", res?.ok ? "ok" : "err");
  });
});

document.getElementById("btn-vmcomp-2")?.addEventListener("click", async (e) => {
  const ramGB = state.snapshot?.hardware?.ramGB || 8;
  const ok = await askConfirm({
    title: "Записать vm_compressor=2 в NVRAM?",
    body: `На Mac с ${ramGB} ГБ ОЗУ подавление свопа может приводить к принудительному закрытию тяжёлых приложений при нехватке памяти. Изменение вступит в силу после перезагрузки (на новых macOS ядро может игнорировать флаг).`,
    confirmLabel: "Записать vm_compressor=2",
  });
  if (!ok) return;
  await withButtonBusy(e.currentTarget, "Запись…", async () => {
    const res = await rpc("setVmCompressorMode", { mode: 2 });
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Готово", res?.ok ? "ok" : "err");
  });
});

document.getElementById("btn-vmcomp-4")?.addEventListener("click", async (e) => {
  await withButtonBusy(e.currentTarget, "Сброс…", async () => {
    const res = await rpc("setVmCompressorMode", { mode: 4 });
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Стандартный режим восстановлен", res?.ok ? "ok" : "err");
  });
});

document.getElementById("btn-unfreeze-all")?.addEventListener("click", async (e) => {
  await withButtonBusy(e.currentTarget, "Возобновление…", async () => {
    const res = await rpc("unfreezeAll", {});
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Все процессы разморожены", res?.ok ? "ok" : "err");
  });
});

// Process sort seg
const procSeg = document.getElementById("proc-sort-seg");
procSeg?.querySelectorAll("[data-sort]").forEach((btn, idx) => {
  btn.addEventListener("click", () => {
    state.procSort = btn.dataset.sort;
    procSeg.querySelectorAll("[data-sort]").forEach((b, i) => b.setAttribute("aria-selected", i === idx ? "true" : "false"));
    updateSegClip(procSeg, idx, 2);
    if (state.snapshot?.processes) renderProcesses(state.snapshot.processes, true);
  });
});

// Stabilize live lists: hover pause + manual pin button for Findings
const findingsHostEl = document.getElementById("findings-list");
const btnPinFindings = document.getElementById("btn-pin-findings");

btnPinFindings?.addEventListener("click", () => {
  state.findingsPinned = !state.findingsPinned;
  btnPinFindings.setAttribute("aria-pressed", state.findingsPinned ? "true" : "false");
  btnPinFindings.textContent = state.findingsPinned ? "Зафиксировано" : "Зафиксировать";
  btnPinFindings.className = state.findingsPinned ? "btn btn-preset-active btn-sm" : "btn btn-ghost btn-sm";
  if (!state.findingsPinned && state.snapshot) {
    renderFindings(state.snapshot, true);
  }
});

findingsHostEl?.addEventListener("pointerenter", () => {
  state.findingsHoverLock = true;
});
findingsHostEl?.addEventListener("pointerleave", () => {
  state.findingsHoverLock = false;
  if (state.findingsPendingRender && !state.findingsPinned && state.snapshot) {
    renderFindings(state.snapshot, true);
  }
});
findingsHostEl?.addEventListener("focusin", () => {
  state.findingsHoverLock = true;
});
findingsHostEl?.addEventListener("focusout", (e) => {
  if (!findingsHostEl.contains(e.relatedTarget)) {
    state.findingsHoverLock = false;
    if (state.findingsPendingRender && !state.findingsPinned && state.snapshot) {
      renderFindings(state.snapshot, true);
    }
  }
});

const procTbodyEl = document.getElementById("proc-tbody");
procTbodyEl?.addEventListener("pointerenter", () => {
  state.procHoverLock = true;
});
procTbodyEl?.addEventListener("pointerleave", () => {
  state.procHoverLock = false;
  if (state.procPendingRender && state.snapshot?.processes) {
    renderProcesses(state.snapshot.processes, true);
  }
});

async function handleQuitProcess(pid, name, force) {
  const ok = await askConfirm({
    title: `Завершить процесс ${name}?`,
    body: `Будет отправлен сигнал ${force ? "SIGKILL" : "SIGTERM"} процессу PID ${pid}. Несохранённые данные в этом приложении будут потеряны.`,
    confirmLabel: "Завершить процесс",
  });
  if (!ok) return;
  const res = await rpc("quitProcess", { pid, force });
  state.stickyFlaggedProcs.delete(pid);
  if (res?.data) renderSnapshot(res.data, { forceLists: true });
  showToast(res?.message || "Выполнено", res?.ok ? "ok" : "err");
}

// LaunchAgents & Kexts
document.getElementById("agent-search")?.addEventListener("input", (e) => {
  state.agentQuery = e.currentTarget.value;
  if (state.snapshot?.startup) renderStartup(state.snapshot.startup);
});
document.querySelectorAll("[data-agent-filter]").forEach((btn) => {
  btn.addEventListener("click", () => {
    state.agentFilter = btn.dataset.agentFilter;
    document.querySelectorAll("[data-agent-filter]").forEach((b) => b.classList.toggle("is-active", b === btn));
    if (state.snapshot?.startup) renderStartup(state.snapshot.startup);
  });
});

async function handleToggleAgent(agent, btn) {
  await withButtonBusy(btn, "Выполнение…", async () => {
    const res = await rpc("toggleAgent", { scope: agent.scope, filename: agent.filename, enable: !agent.enabled });
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Готово", res?.ok ? "ok" : "err");
  });
}

document.getElementById("btn-disable-recommended")?.addEventListener("click", async (e) => {
  const ok = await askConfirm({
    title: "Отключить лишние фоновые агенты?",
    body: "Файлы LaunchAgents/LaunchDaemons (Adobe, CCleaner, апдейтеры и остатки) будут выгружены и перенесены в резервную папку MachTune. Любой из них можно вернуть в 1 клик.",
    confirmLabel: "Отключить и сохранить бэкап",
  });
  if (!ok) return;
  await withButtonBusy(e.currentTarget, "Очистка…", async () => {
    const res = await rpc("disableRecommendedAgents", {});
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Готово", res?.ok ? "ok" : "err");
  });
});

async function handleToggleKext(kext, btn) {
  await withButtonBusy(btn, "Выполнение…", async () => {
    const res = await rpc("toggleKext", { name: kext.name, quarantine: !kext.quarantined });
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Готово", res?.ok ? "ok" : "err");
  });
}

document.querySelectorAll("[data-open-settings]").forEach((btn) => {
  btn.addEventListener("click", () => rpc("openSystemSettings", { pane: btn.dataset.openSettings }));
});

// Network, AWDL, DNS, Power & Caffeinate
document.getElementById("sw-awdl")?.addEventListener("change", async (e) => {
  const res = await rpc("setAwdl", { up: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Статус awdl0 обновлён", res?.ok ? "ok" : "err");
});

document.getElementById("btn-run-ping")?.addEventListener("click", async (e) => {
  const host = document.getElementById("input-ping-host")?.value.trim() || "192.168.1.1";
  await withButtonBusy(e.currentTarget, "Замер…", async () => {
    const res = await rpc("pingGateway", { host });
    const d = res?.data;
    const strip = document.getElementById("ping-result");
    if (!d?.ok) {
      showToast(`Не удалось пропинговать ${host}`, "err");
      return;
    }
    strip.hidden = false;
    document.getElementById("p-min").textContent = `${fmtDec.format(d.minMs)}\u00a0мс`;
    document.getElementById("p-avg").textContent = `${fmtDec.format(d.avgMs)}\u00a0мс`;
    document.getElementById("p-max").textContent = `${fmtDec.format(d.maxMs)}\u00a0мс`;
    document.getElementById("p-jit").textContent = `${fmtDec.format(d.jitterMs)}\u00a0мс`;
    const maxBar = Math.max(10, ...d.samples);
    document.getElementById("ping-bars").innerHTML = d.samples
      .map((ms) => `<div class="ping-bar-col"><div class="ping-bar" style="height:${Math.max(4, Math.round((ms / maxBar) * 32))}px"></div><span class="ping-bar-ms mono">${Math.round(ms)}</span></div>`)
      .join("");
  });
});

document.querySelectorAll("[data-dns-preset]").forEach((btn) => {
  btn.addEventListener("click", async () => {
    await withButtonBusy(btn, "…", async () => {
      const res = await rpc("setDnsPreset", { preset: btn.dataset.dnsPreset });
      if (res?.data) renderSnapshot(res.data);
      showToast(res?.message || "DNS обновлён", res?.ok ? "ok" : "err");
    });
  });
});

document.getElementById("btn-flush-dns")?.addEventListener("click", async (e) => {
  await withButtonBusy(e.currentTarget, "Сброс…", async () => {
    const res = await rpc("flushDnsCache", {});
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Кэш DNS очищен", res?.ok ? "ok" : "err");
  });
});

document.getElementById("btn-bench-dns")?.addEventListener("click", async (e) => {
  await withButtonBusy(e.currentTarget, "Замер…", async () => {
    const res = await rpc("benchmarkDns", {});
    const out = document.getElementById("dns-bench-out");
    if (!out || !Array.isArray(res?.data)) return;
    out.hidden = false;
    out.innerHTML = res.data
      .map(
        (r, i) => `
        <div class="dns-bench-row">
          <span>${esc(r.name)} <code translate="no">${esc(r.ip)}</code></span>
          <span class="status-tag ${r.ok ? (i === 0 ? "status-ok" : "status-neutral") : "status-danger"} mono">
            ${r.ok ? `${fmtDec.format(r.avgMs)}\u00a0мс` : "недоступен"}
          </span>
        </div>`
      )
      .join("");
  });
});

document.querySelectorAll("[data-caff-min]").forEach((btn) => {
  btn.addEventListener("click", async () => {
    const min = Number(btn.dataset.caffMin);
    const res = await rpc("setCaffeinate", { enabled: min >= 0, minutes: Math.max(0, min) });
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Caffeinate обновлён", res?.ok ? "ok" : "err");
  });
});

document.getElementById("sw-lpm")?.addEventListener("change", async (e) => {
  const res = await rpc("setLowPowerMode", { enabled: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Энергосбережение обновлено", res?.ok ? "ok" : "err");
});

function updateGpuRangeLabel(val) {
  const out = document.getElementById("out-gpu-wired");
  if (out) out.textContent = val <= 0 ? "Авто (0)" : `${fmtInt.format(val)}\u00a0МБ`;
}
document.getElementById("range-gpu-wired")?.addEventListener("input", (e) => updateGpuRangeLabel(Number(e.currentTarget.value)));

document.getElementById("kernel-form")?.addEventListener("submit", async (e) => {
  e.preventDefault();
  const btn = document.getElementById("btn-apply-kernel");
  const disableSleepWake = document.getElementById("sw-powernap").checked;
  await withButtonBusy(btn, "Применение…", async () => {
    const res = await rpc("applyKernelBatch", {
      gpuWiredLimitMB: Number(document.getElementById("range-gpu-wired").value),
      lowpriThrottle: !document.getElementById("sw-lowpri").checked,
      tcpBufBytes: Number(document.getElementById("select-tcp-buf").value),
      tcpDelayedAck: Number(document.getElementById("select-dack").value),
      powernap: !disableSleepWake,
      tcpkeepalive: !disableSleepWake,
      hibernatemode: document.getElementById("sw-hib").checked ? 0 : 3,
    });
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Параметры применены", res?.ok ? "ok" : "err");
  });
});

// Storage Caches & Spotlight
document.getElementById("btn-clean-caches")?.addEventListener("click", async (e) => {
  const ids = [...state.selectedCaches];
  if (!ids.length) {
    showToast("Выберите хотя бы один кэш для очистки", "err");
    return;
  }
  await withButtonBusy(e.currentTarget, "Очистка…", async () => {
    const res = await rpc("cleanCaches", { ids });
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Кэши очищены", res?.ok ? "ok" : "err");
  });
});

document.getElementById("btn-thin-snaps")?.addEventListener("click", async (e) => {
  await withButtonBusy(e.currentTarget, "Очистка…", async () => {
    const res = await rpc("thinSnapshots", {});
    if (res?.data) renderSnapshot(res.data);
    showToast(res?.message || "Снимки очищены", res?.ok ? "ok" : "err");
  });
});

document.getElementById("btn-pick-spot-folder")?.addEventListener("click", async () => {
  const res = await rpc("pickSpotlightExcludeFolder", {});
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Готово", res?.ok ? "ok" : "err");
});

document.getElementById("sw-spotlight-global")?.addEventListener("change", async (e) => {
  const res = await rpc("setSpotlightGlobal", { enabled: e.currentTarget.checked });
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Spotlight обновлён", res?.ok ? "ok" : "err");
});

// Theme & Rollback
const themeSeg = document.getElementById("theme-seg");
themeSeg?.querySelectorAll("[data-theme-choice]").forEach((btn) => {
  btn.addEventListener("click", () => applyThemeChoice(btn.dataset.themeChoice, true));
});

async function handleRollback() {
  const ok = await askConfirm({
    title: "Откатить все изменения MachTune?",
    body: "Будут разморожены все процессы, возвращены стандартные анимации, масштаб экрана, параметры sysctl/pmset, DNS, включён awdl0 и восстановлены агенты из бэкапа.",
    confirmLabel: "Выполнить полный откат",
  });
  if (!ok) return;
  const res = await rpc("rollbackAll", {});
  if (res?.data) renderSnapshot(res.data);
  showToast(res?.message || "Откат выполнен", res?.ok ? "ok" : "err");
}
document.getElementById("btn-open-rollback")?.addEventListener("click", handleRollback);
document.getElementById("btn-rollback-page")?.addEventListener("click", handleRollback);

// ============================================================================
// Boot & Lifecycle
// ============================================================================
hydrateIcons();
let initialTheme = "system";
try {
  const s = localStorage.getItem("color-scheme");
  if (s === "light" || s === "dark") initialTheme = s;
} catch (_) {}
applyThemeChoice(initialTheme, false);
updateSegClip(procSeg, 0, 2);

const initialHash = window.location.hash.replace("#", "");
switchView(VIEWS[initialHash] ? initialHash : "overview", false);

refreshSnapshot(true);

clearInterval(state.pollTimer);
state.pollTimer = setInterval(() => {
  if (document.hidden) return;
  state.pollTick += 1;
  const needHeavy = state.view === "startup" || state.view === "hardware" || state.pollTick % 2 === 0;
  refreshSnapshot(needHeavy);
}, 2600);
