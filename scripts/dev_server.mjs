// Zero-dependency local dev & visual preview server for MachTune v2 web UI.
import http from "node:http";
import { readFileSync, existsSync, statSync, readdirSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { extname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import os from "node:os";

const WEB_ROOT = resolve(fileURLToPath(new URL("../web", import.meta.url)));
const PORT = Number(process.env.PORT || 4173);

const MIME = {
  ".html": "text/html; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".js": "application/javascript; charset=utf-8",
  ".woff2": "font/woff2",
  ".svg": "image/svg+xml",
  ".json": "application/json; charset=utf-8",
  ".png": "image/png",
};

function run(cmd, args) {
  try { return execFileSync(cmd, args, { encoding: "utf8", timeout: 4000 }).trim(); } catch { return ""; }
}

const previewOverrides = {
  awdlUp: null,
  tcpAutoRcvBufMax: 4194304,
  tcpDelayedAck: 3,
  somaxconn: 128,
  gpuWiredLimitMB: 0,
  lowpriThrottle: true,
  powernap: true,
  tcpkeepalive: true,
  hibernatemode: 3,
  ditherEnabled: false,
  fastDock: true,
};

function getPreviewSnapshot() {
  const model = run("sysctl", ["-n", "hw.model"]) || "Mac14,2";
  const chip = run("sysctl", ["-n", "machdep.cpu.brand_string"]) || "Apple M2";
  const ramGB = Math.round(Number(run("sysctl", ["-n", "hw.memsize"]) || 8589934592) / (1024 ** 3));
  const osVer = run("sw_vers", ["-productVersion"]) || "26.5";
  const osBuild = run("sw_vers", ["-buildVersion"]) || "25F71";
  const swapRaw = run("sysctl", ["-n", "vm.swapusage"]);
  const swapUsed = Number((swapRaw.match(/used = ([0-9.]+)M/) || [])[1] || 2810);
  const swapTotal = Number((swapRaw.match(/total = ([0-9.]+)M/) || [])[1] || 4096);
  const load = os.loadavg().map((n) => Math.round(n * 100) / 100);
  const awdlUp = run("/sbin/ifconfig", ["awdl0"]).includes("<UP,");
  const csr = run("csrutil", ["status"]).toLowerCase().includes("enabled");
  const ssv = run("csrutil", ["authenticated-root", "status"]).toLowerCase().includes("enabled");
  const fv = run("fdesetup", ["status"]).toLowerCase().includes("is on");

  const psRaw = run("/bin/ps", ["-axo", "pid,uid,rss,%cpu,comm"]);
  const myUid = process.getuid();
  const procs = [];
  for (const line of psRaw.split("\n").slice(1)) {
    const m = line.trim().match(/^(\d+)\s+(\d+)\s+(\d+)\s+([0-9.]+)\s+(.+)$/);
    if (!m) continue;
    const pid = Number(m[1]), uid = Number(m[2]), rssMB = Math.round(Number(m[3]) / 1024), cpuPct = Number(m[4]), path = m[5];
    const name = path.split("/").pop();
    const isSystem = path.startsWith("/System/") || path.startsWith("/usr/") || path.startsWith("/sbin/") || uid === 0;
    const canQuit = uid === myUid && !isSystem && name !== "WindowServer";
    const flagged = /Dynamic Wallpaper|FullScreenFixer|CCleaner|Adobe/i.test(path) || (cpuPct > 15 && canQuit);
    procs.push({ pid, uid, name, path, rssMB, cpuPct, isSystem, canQuit, flagged, powerMode: "normal", smartEco: false });
  }
  procs.sort((a, b) => (b.rssMB + b.cpuPct * 25) - (a.rssMB + a.cpuPct * 25));

  const agents = [];
  for (const [scope, dir, needsRoot] of [["user-agent", join(os.homedir(), "Library/LaunchAgents"), false], ["system-agent", "/Library/LaunchAgents", true], ["system-daemon", "/Library/LaunchDaemons", true]]) {
    if (!existsSync(dir)) continue;
    for (const f of readdirSync(dir).filter((n) => n.endsWith(".plist")).sort()) {
      const label = f.replace(/\.plist$/, "");
      const rec = /ccleaner|piriform|adobe|armdc|google\.keystone|googleupdater|microsoft\.auto|bluestacks|o\+connect/i.test(label);
      const category = /ccleaner/i.test(label) ? "Очистка/Мусор" : /adobe|armdc/i.test(label) ? "Adobe" : /google|microsoft/i.test(label) ? "Апдейтер" : /zapret|happ|shimo|proxy/i.test(label) ? "Сеть/VPN" : "Фон";
      agents.push({ id: `${scope}:${f}`, label, filename: f, scope, needsRoot, enabled: true, running: false, category, recommendedDisable: rec, note: rec ? "Рекомендуется отключить" : "Фоновый сервис" });
    }
  }

  const chipShort = chip.replace(/^Apple\s+/i, "").trim() || "Mac";
  return {
    hardware: { model, chip, chipShort, pCores: 4, eCores: 4, ramGB, ssdModel: "APPLE SSD AP0512Z", osVersion: osVer, osBuild, security: { sipEnabled: csr, ssvEnabled: ssv, gatekeeperEnabled: false, fileVaultOn: fv } },
    cpu: { user: 22.4, sys: 14.8, idle: 62.8, total: 37.2, loadAvg: load },
    memory: {
      totalMB: ramGB * 1024, usedMB: Math.round(ramGB * 1024 * 0.88), wiredMB: 2106, compressedMB: 3040, freeMB: 240,
      swapTotalMB: Math.round(swapTotal), swapUsedMB: Math.round(swapUsed), swapWrittenGB: 123.4, swapWriteMBs: 1.4,
      swapFiles: [{ name: "swapfile0", sizeMB: 1024 }, { name: "swapfile1", sizeMB: 1024 }, { name: "swapfile2", sizeMB: 1024 }, { name: "swapfile3", sizeMB: 1024 }],
      compressorRatio: 2.34, compressorMode: 4, bootArgs: "",
      pressureRatio: Math.min(1, 0.57 + Math.min(1, swapUsed / 4096) * 0.35),
    },
    gpu: { cores: 10, model: "Apple M2", utilPct: 28, rendererPct: 26, allocMB: 2480, inUseMB: 842 },
    battery: { present: true, cycles: 508, designMah: 4563, rawMaxMah: 3522, healthPct: 77.2, currentPct: 80, isCharging: false, externalConnected: true, tempC: 30.8, battWatts: -0.2, adapterWatts: 34.8 },
    disk: { readGB: 785.2, writtenGB: 205.4, freeGB: 191.2, totalGB: 460.4 },
    thermal: {
      socMaxC: 54.8, socAvgC: 51.2, nandC: 39.0, batteryC: 29.4, caseC: 38.6, sensorCount: 30,
      thermalState: "nominal", thermalLabel: "Норма",
      sensors: [
        { name: "PMU tdie1", group: "SoC M2", tempC: 54.8 },
        { name: "PMU tdie2", group: "SoC M2", tempC: 52.9 },
        { name: "PMU tdie5", group: "SoC M2", tempC: 51.4 },
        { name: "PMU2 tdie3", group: "SoC M2", tempC: 48.9 },
        { name: "NAND CH0 temp", group: "SSD NAND", tempC: 39.0 },
        { name: "gas gauge battery", group: "Батарея", tempC: 29.4 },
      ],
    },
    history: {
      cpu: [18, 22, 26, 31, 29, 25, 34, 38, 35, 28, 33, 37.2],
      gpu: [12, 15, 22, 18, 25, 30, 27, 24, 29, 31, 26, 28],
      swapMB: [2480, 2510, 2560, 2620, 2680, 2710, 2750, 2790, 2800, 2810, 2805, Math.round(swapUsed)],
      socTempC: [49.2, 50.1, 51.0, 52.4, 53.1, 52.8, 54.0, 55.2, 54.9, 54.5, 54.6, 54.8],
      battWatts: [4.2, 5.1, 4.8, 6.2, 5.9, 4.4, 3.8, 2.9, 1.4, 0.5, 0.3, 0.2],
    },
    wifiRadio: { connected: true, interface: "en0", rssi: -54, noise: -92, snr: 38, txRateMbps: 864, channel: 48, band: "5 ГГц", widthMHz: 80, phyMode: "Wi-Fi 6 (802.11ax)", quality: "Отлично для стриминга" },
    ssdSmart: { valid: true, criticalWarning: 0, availableSparePct: 100, availableSpareThresholdPct: 99, percentageUsed: 2, healthRemainingPct: 98, temperatureC: 38.9, tbRead: 152.73, tbWritten: 85.85, powerCycles: 431, powerOnHours: 2159, unsafeShutdowns: 44, mediaErrors: 0 },
    mouse: { linearMouse: true, mouseScaling: 1.0, naturalScroll: true },
    focus8GB: { active: false, frozenCount: 0, savedMB: 0, targetApps: ["Yandex", "Google Chrome", "AyuGram", "Telegram", "Dynamic Wallpaper"] },
    watchdog: { enabled: false, activeTrigger: "", apps: ["Moonlight", "Steam Link", "Virtual Desktop Streamer", "LM Studio", "PlayCover"], actions: { pauseWallpaper: true, freezeFocus: false, metalHud: false, caffeinate: true } },
    listeningPorts: [
      { pid: 4120, name: "node", user: "tsifrokayf", port: 4173, endpoint: "127.0.0.1:4173", canKill: true },
      { pid: 5210, name: "LM Studio", user: "tsifrokayf", port: 1234, endpoint: "127.0.0.1:1234", canKill: true },
      { pid: 410, name: "ControlCe", user: "tsifrokayf", port: 5000, endpoint: "*:5000", canKill: false },
    ],
    appleDaemons: [
      { name: "photoanalysisd", desc: "Анализ лиц и сцен в приложении Фото", pid: 7812, running: true, canThrottle: true, rssMB: 112, cpuPct: 6.4, throttled: false },
      { name: "mediaanalysisd", desc: "Индексация видео и Live Text", pid: 7904, running: true, canThrottle: true, rssMB: 84, cpuPct: 2.1, throttled: false },
      { name: "mds_stores", desc: "Запись индексов Spotlight на SSD", pid: 312, running: true, canThrottle: false, rssMB: 196, cpuPct: 1.8, throttled: false },
      { name: "triald", desc: "Фоновые A/B-эксперименты Apple", pid: 0, running: false, canThrottle: false, rssMB: 0, cpuPct: 0, throttled: false },
      { name: "cloudd", desc: "Фоновая синхронизация iCloud", pid: 1094, running: true, canThrottle: true, rssMB: 48, cpuPct: 0.4, throttled: false },
    ],
    network: { awdlUp: previewOverrides.awdlUp ?? awdlUp, ip: "192.168.1.55", router: "192.168.1.1", wifiDns: [], resolverCount: 11, tunnels: [{ name: "utun0", addr: "fe80::1" }, { name: "utun3", addr: "100.64.0.1" }] },
    display: {
      width: 1500, height: 975, pixelWidth: 3000, pixelHeight: 1950, refreshRate: 60, isInteger2x: false, ditherEnabled: previewOverrides.ditherEnabled, ditherControllers: 2, metalHudEnabled: false,
      modes: [
        { id: 122, width: 1280, height: 832, pixelWidth: 2560, pixelHeight: 1664, refreshRate: 60, isCurrent: false, isInteger2x: true },
        { id: 158, width: 1440, height: 936, pixelWidth: 2880, pixelHeight: 1872, refreshRate: 60, isCurrent: false, isInteger2x: false },
        { id: 169, width: 1500, height: 975, pixelWidth: 3000, pixelHeight: 1950, refreshRate: 60, isCurrent: true, isInteger2x: false },
      ],
    },
    audio: { hfpGuardEnabled: false, currentInput: "Микрофон MacBook Air", currentInputIsBluetooth: false, currentOutput: "Динамики MacBook Air", currentOutputIsBluetooth: false, inputs: [{ id: 1, name: "Микрофон MacBook Air", isBluetooth: false, isBuiltIn: true, isCurrent: true }] },
    caffeinate: { active: false, remainingMin: 0, indefinite: false },
    automation: { autoWatchdog: false, activeTrigger: "", menuBar: true, launchAtLogin: false, batteryAutoProfile: false, smartEcoApps: [], frozenCount: 0, eCoreCount: 0 },
    uiDefaults: { fastDock: previewOverrides.fastDock, fastWindows: previewOverrides.fastDock, fastKeyboard: previewOverrides.fastDock, crispFonts: previewOverrides.fastDock },
    kernelSysctl: { gpuWiredLimitMB: previewOverrides.gpuWiredLimitMB, lowpriThrottle: previewOverrides.lowpriThrottle, tcpAutoRcvBufMax: previewOverrides.tcpAutoRcvBufMax, tcpAutoSndBufMax: previewOverrides.tcpAutoRcvBufMax, tcpDelayedAck: previewOverrides.tcpDelayedAck, somaxconn: previewOverrides.somaxconn },
    pmset: { powernap: previewOverrides.powernap, tcpkeepalive: previewOverrides.tcpkeepalive, hibernatemode: previewOverrides.hibernatemode, lowpowermode: false },
    author: { name: "Tsifrokayf", version: "3.1.0", githubUrl: "https://github.com/Tsifrokayf/MachTune", profileUrl: "https://github.com/Tsifrokayf", donateUrl: "https://pay.cloudtips.ru/p/d783fec6", donateProvider: "CloudTips" },
    updater: { status: "up_to_date", currentVersion: "3.1.0", latestVersion: "3.1.0", hasUpdate: false, releaseName: "MachTune v3.1.0", notes: "", htmlUrl: "https://github.com/Tsifrokayf/MachTune/releases", downloadUrl: "", assetName: "", assetSizeKB: 610, checkedAt: new Date().toISOString(), error: "" },
    hasBackup: true,
    auditLog: [{ ts: new Date().toISOString(), action: "Инициализация MachTune v2", command: "IOKit + CoreGraphics + CoreAudio", ok: true, output: "Телеметрия подключена" }],
    processes: procs.slice(0, 24),
    guiApps: [
      { name: "Dynamic Wallpaper", pid: 3525, isWallpaper: true, smartEco: false, paused: false, ecore: false },
      { name: "Yandex", pid: 2384, isWallpaper: false, smartEco: false, paused: false, ecore: false },
      { name: "AyuGram", pid: 2500, isWallpaper: false, smartEco: false, paused: false, ecore: false },
      { name: "FullScreenFixer", pid: 2512, isWallpaper: false, smartEco: false, paused: false, ecore: false },
    ],
    startup: {
      agents,
      kexts: [{ name: "HighPointIOP.kext", loaded: false, quarantined: false }, { name: "HighPointRR.kext", loaded: false, quarantined: false }, { name: "HoRNDIS.kext", loaded: false, quarantined: false }],
      systemExtensions: [
        { name: "Karabiner-DriverKit-VirtualHIDDevice", bundleID: "org.pqrs.Karabiner-DriverKit-VirtualHIDDevice" },
        { name: "Tailscale Network Extension", bundleID: "io.tailscale.ipn.macsys.network-extension" },
      ],
    },
    storage: {
      caches: [
        { id: "xcode_dd", name: "Xcode DerivedData", sizeMB: 0, note: "Временные артефакты сборок Xcode" },
        { id: "homebrew", name: "Кэш Homebrew", sizeMB: 42.1, note: "Скачанные архивы пакетов brew" },
        { id: "yandex_cache", name: "Кэш Яндекс Браузера", sizeMB: 318.4, note: "Временный кэш сайтов (без куки и паролей)" },
        { id: "npm_cache", name: "Кэш npm", sizeMB: 128.6, note: "Локальный кэш пакетов Node.js" },
        { id: "downloads_dmg", name: "Установщики .dmg / .pkg в Загрузках (2)", sizeMB: 412.0, note: "Устаревшие образы установщиков в ~/Downloads (переносятся в Корзину)" },
        { id: "user_logs", name: "Логи приложений (~/Library/Logs)", sizeMB: 64.0, note: "Накопленные диагностические журналы" },
      ],
      heavyFolders: [
        { name: "LM Studio (модели)", path: join(os.homedir(), ".lmstudio/models"), sizeMB: 4920.5, note: "Веса локальных LLM (.gguf / MLX)" },
        { name: "PlayCover (iOS игры)", path: join(os.homedir(), "Library/Containers/io.playcover.PlayCover"), sizeMB: 1840.2, note: "Установленные IPA-приложения и данные" },
      ],
      spotlightEnabled: true,
      snapshotsCount: 0,
      spotlightFolders: [
        { name: "Desktop", path: join(os.homedir(), "Desktop"), excluded: false },
        { name: "Downloads", path: join(os.homedir(), "Downloads"), excluded: false },
      ],
    },
  };
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, `http://127.0.0.1:${PORT}`);
  if (url.pathname === "/api/rpc" && req.method === "POST") {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", () => {
      try {
        const { method, params = {} } = JSON.parse(body || "{}");
        if (method === "getSnapshot") {
          res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ ok: true, data: getPreviewSnapshot() }));
        } else if (method === "applyPreset") {
          if (params.preset === "streaming") {
            previewOverrides.awdlUp = false; previewOverrides.tcpAutoRcvBufMax = 8388608; previewOverrides.tcpDelayedAck = 2; previewOverrides.somaxconn = 512;
          } else if (params.preset === "ssd_silent") {
            previewOverrides.powernap = false; previewOverrides.tcpkeepalive = false; previewOverrides.hibernatemode = 0; previewOverrides.ditherEnabled = false; previewOverrides.fastDock = true;
          } else if (params.preset === "llm") {
            previewOverrides.gpuWiredLimitMB = 6656; previewOverrides.lowpriThrottle = false;
          } else if (params.preset === "stock_kernel") {
            previewOverrides.awdlUp = true; previewOverrides.tcpAutoRcvBufMax = 4194304; previewOverrides.tcpDelayedAck = 3; previewOverrides.somaxconn = 128;
            previewOverrides.gpuWiredLimitMB = 0; previewOverrides.lowpriThrottle = true; previewOverrides.powernap = true; previewOverrides.tcpkeepalive = true; previewOverrides.hibernatemode = 3;
          }
          res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ ok: true, message: "Профиль применён (предпросмотр)", data: getPreviewSnapshot() }));
        } else if (method === "revertPreset") {
          if (params.preset === "streaming") {
            previewOverrides.awdlUp = true; previewOverrides.tcpAutoRcvBufMax = 4194304; previewOverrides.tcpDelayedAck = 3; previewOverrides.somaxconn = 128;
          } else if (params.preset === "ssd_silent") {
            previewOverrides.powernap = true; previewOverrides.tcpkeepalive = true; previewOverrides.hibernatemode = 3; previewOverrides.ditherEnabled = true; previewOverrides.fastDock = false;
          } else if (params.preset === "llm") {
            previewOverrides.gpuWiredLimitMB = 0; previewOverrides.lowpriThrottle = true;
          }
          res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ ok: true, message: "Профиль сброшен (предпросмотр)", data: getPreviewSnapshot() }));
        } else if (method === "setDithering") {
          previewOverrides.ditherEnabled = Boolean(params.enabled);
          res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ ok: true, message: `Предпросмотр: AppleCLCD2.enableDither = ${previewOverrides.ditherEnabled ? "Yes" : "No"}`, data: getPreviewSnapshot() }));
        } else if (method === "checkUpdates") {
          res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ ok: true, message: "У вас установлена последняя версия (v3.1.0)", data: getPreviewSnapshot() }));
        } else if (method === "pingGateway") {
          res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ ok: true, data: { ok: true, host: "192.168.1.1", samples: [2.1, 2.4, 3.8, 1.9, 2.2, 4.1, 2.0, 2.3], minMs: 1.9, avgMs: 2.6, maxMs: 4.1, jitterMs: 2.2 } }));
        } else if (method === "benchmarkDns") {
          res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ ok: true, data: [{ name: "Cloudflare", ip: "1.1.1.1", ok: true, avgMs: 12.4 }, { name: "Яндекс DNS", ip: "77.88.8.8", ok: true, avgMs: 18.2 }, { name: "Google", ip: "8.8.8.8", ok: true, avgMs: 21.5 }, { name: "Quad9", ip: "9.9.9.9", ok: true, avgMs: 24.8 }] }));
        } else {
          res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ ok: true, message: `Режим предпросмотра: ${method} работает в MachTune.app`, data: getPreviewSnapshot() }));
        }
      } catch (err) {
        res.writeHead(500, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: false, message: String(err) }));
      }
    });
    return;
  }

  const rel = url.pathname === "/" ? "/index.html" : url.pathname;
  const full = resolve(join(WEB_ROOT, rel.replace(/^\/+/, "")));
  if (!full.startsWith(WEB_ROOT) || !existsSync(full) || statSync(full).isDirectory()) {
    res.writeHead(404);
    res.end("Not found");
    return;
  }
  const ext = extname(full);
  res.writeHead(200, { "Content-Type": MIME[ext] || "application/octet-stream", "Cache-Control": "no-cache" });
  res.end(readFileSync(full));
});

server.listen(PORT, "127.0.0.1", () => {
  console.log(`MachTune v2 preview server listening on http://127.0.0.1:${PORT}`);
});
