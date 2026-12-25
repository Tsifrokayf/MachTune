import Foundation
import CoreGraphics
import CoreAudio
import IOKit
import AppKit

// MARK: - SystemEngine v2.0
// Native Apple Silicon telemetry, CoreGraphics display control, IOKit AppleCLCD2 dithering,
// Swap & RAM compressor diagnostics + purge + expert boot-args,
// App Eco Mode (E-cores taskpolicy + Smart Eco pause + manual SIGSTOP/SIGCONT),
// Auto-Watchdog for gaming/streaming/LLM, Metal Performance HUD, Caffeinate,
// DNS presets & benchmark, CoreAudio HFP guard, Spotlight & safe cache cleaner.

final class SystemEngine {
    static let shared = SystemEngine()

    private let appSupportDir: URL
    private let backupURL: URL
    private let configURL: URL
    private let disabledAgentsDir: URL
    private let disabledKextsDir: URL
    private let stateLock = NSLock()
    private var auditLog: [[String: Any]] = []

    // CPU & Swap delta tracking
    private var prevUserTicks: UInt64 = 0
    private var prevSysTicks: UInt64 = 0
    private var prevIdleTicks: UInt64 = 0
    private var prevNiceTicks: UInt64 = 0
    private var hasCpuBaseline = false
    private var prevSwapouts: UInt64 = 0
    private var prevSwapSampleTime: Date?
    private var lastSwapWriteMBs: Double = 0.0

    // Runtime managed process power states (ALWAYS restored on exit!)
    private var manualFrozenPids = Set<Int32>()
    private var smartPausedPids = Set<Int32>()
    private var focusFrozenPids = Set<Int32>()
    private var eCorePids = Set<Int32>()
    private var batteryProfileEcorePids = Set<Int32>()
    private var smartEcoApps = Set<String>()       // App names under Smart Eco
    private var focusTargetApps = Set<String>([
        "Yandex", "Google Chrome", "AyuGram", "Telegram", "Dynamic Wallpaper", "Discord", "Spotify", "Slack"
    ])
    private var focus8GBActive: Bool = false
    private var focusSavedMB: Int = 0
    private var watchdogApps = Set<String>([
        "Moonlight", "Steam Link", "Virtual Desktop Streamer", "LM Studio", "PPSSPPSDL", "Vita3K", "PlayCover", "GameHub"
    ])
    private(set) var autoWatchdogEnabled: Bool = false
    private(set) var autoWatchdogActiveTrigger: String? = nil
    private var watchdogActionPauseWallpaper: Bool = true
    private var watchdogActionFocus8GB: Bool = false
    private var watchdogActionMetalHud: Bool = false
    private var watchdogActionCaffeinate: Bool = true
    private var watchdogAppliedHud: Bool = false
    private var watchdogAppliedCaff: Bool = false
    private var watchdogAppliedFocus: Bool = false
    private(set) var menuBarEnabled: Bool = true
    private var keepDitherOff: Bool = false
    private var batteryAutoProfileEnabled: Bool = false

    // Caffeinate child process handle
    private var caffeinateProc: Process?
    private var caffeinateEndsAt: Date?

    // Static hardware info cached once
    private var cachedStaticInfo: [String: Any]?

    // Callback to sync MenuBarController from main.swift
    var onMenuBarUpdate: ((Bool, String, Double, Int, Double, Double, Int, Bool, Bool, Bool, Bool, Bool) -> Void)?

    private init() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MachTune", isDirectory: true)
        appSupportDir = base
        backupURL = base.appendingPathComponent("backup.json")
        configURL = base.appendingPathComponent("config.json")
        disabledAgentsDir = base.appendingPathComponent("DisabledAgents", isDirectory: true)
        disabledKextsDir = base.appendingPathComponent("DisabledKexts", isDirectory: true)

        try? fm.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: disabledAgentsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: disabledKextsDir, withIntermediateDirectories: true)

        _ = sampleCpuUsage()
        loadConfig()
        ensureInitialBackup()
    }

    // MARK: - Persistent User Config

    private func loadConfig() {
        guard let data = try? Data(contentsOf: configURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        stateLock.lock()
        if let list = json["smartEcoApps"] as? [String] {
            smartEcoApps = Set(list)
        }
        if let fList = json["focusTargetApps"] as? [String] {
            focusTargetApps = Set(fList)
        }
        if let wList = json["watchdogApps"] as? [String] {
            watchdogApps = Set(wList)
        }
        if let wd = json["autoWatchdogEnabled"] as? Bool {
            autoWatchdogEnabled = wd
        }
        if let v = json["watchdogActionPauseWallpaper"] as? Bool { watchdogActionPauseWallpaper = v }
        if let v = json["watchdogActionFocus8GB"] as? Bool { watchdogActionFocus8GB = v }
        if let v = json["watchdogActionMetalHud"] as? Bool { watchdogActionMetalHud = v }
        if let v = json["watchdogActionCaffeinate"] as? Bool { watchdogActionCaffeinate = v }
        if let mb = json["menuBarEnabled"] as? Bool {
            menuBarEnabled = mb
        }
        if let hfp = json["hfpGuardEnabled"] as? Bool {
            AudioGuard.shared.hfpGuardEnabled = hfp
        }
        if let kd = json["keepDitherOff"] as? Bool {
            keepDitherOff = kd
        }
        if let bp = json["batteryAutoProfileEnabled"] as? Bool {
            batteryAutoProfileEnabled = bp
        }
        stateLock.unlock()
    }

    private func saveConfig() {
        stateLock.lock()
        let obj: [String: Any] = [
            "smartEcoApps": Array(smartEcoApps).sorted(),
            "focusTargetApps": Array(focusTargetApps).sorted(),
            "watchdogApps": Array(watchdogApps).sorted(),
            "autoWatchdogEnabled": autoWatchdogEnabled,
            "watchdogActionPauseWallpaper": watchdogActionPauseWallpaper,
            "watchdogActionFocus8GB": watchdogActionFocus8GB,
            "watchdogActionMetalHud": watchdogActionMetalHud,
            "watchdogActionCaffeinate": watchdogActionCaffeinate,
            "menuBarEnabled": menuBarEnabled,
            "hfpGuardEnabled": AudioGuard.shared.hfpGuardEnabled,
            "keepDitherOff": keepDitherOff,
            "batteryAutoProfileEnabled": batteryAutoProfileEnabled
        ]
        stateLock.unlock()
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) {
            try? data.write(to: configURL)
        }
    }

    // MARK: - Safe Exit Cleanup (NEVER leave any app frozen!)

    func cleanupBeforeExit() {
        stateLock.lock()
        let toResume = manualFrozenPids.union(smartPausedPids).union(focusFrozenPids)
        let toRestoreCores = eCorePids.union(batteryProfileEcorePids)
        manualFrozenPids.removeAll()
        smartPausedPids.removeAll()
        focusFrozenPids.removeAll()
        focus8GBActive = false
        focusSavedMB = 0
        eCorePids.removeAll()
        batteryProfileEcorePids.removeAll()
        stateLock.unlock()

        for pid in toResume {
            kill(pid, SIGCONT)
        }
        for pid in toRestoreCores {
            _ = runProcess("/usr/sbin/taskpolicy", ["-B", "-p", String(pid)])
            _ = runProcess("/usr/bin/renice", ["0", "-p", String(pid)])
        }
        if watchdogAppliedHud {
            _ = setMetalHud(enabled: false)
            watchdogAppliedHud = false
        }
        if let proc = caffeinateProc, proc.isRunning {
            proc.terminate()
        }
        caffeinateProc = nil
        caffeinateEndsAt = nil
        watchdogAppliedCaff = false
        watchdogAppliedFocus = false
    }

    // MARK: - Background Automation Tick (Smart Eco + Auto-Watchdog + Bluetooth HFP Guard)

    func runAutomationTick() {
        // 1. Bluetooth HFP Guard
        AudioGuard.shared.enforceBuiltInMicIfNeeded()

        // 1b. Keep AppleCLCD2 dithering disabled after sleep/mode switch if requested
        stateLock.lock()
        let holdDitherOff = keepDitherOff
        stateLock.unlock()
        if holdDitherOff && getDitheringState() {
            _ = setDithering(enabled: false, silent: true)
        }

        // 2. Clean expired caffeinate
        if let proc = caffeinateProc, !proc.isRunning {
            caffeinateProc = nil
            caffeinateEndsAt = nil
        }

        // 3. Running GUI apps & frontmost app
        let runningApps = NSWorkspace.shared.runningApplications
        let frontmostName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        let myPid = getpid()

        // Check battery state
        let batt = sampleBattery()
        let onBattery = !(batt["externalConnected"] as? Bool ?? true)

        stateLock.lock()
        let ecoSet = smartEcoApps
        let wdEnabled = autoWatchdogEnabled
        let wdTriggers = watchdogApps
        let wdPauseWP = watchdogActionPauseWallpaper
        let wdFocus = watchdogActionFocus8GB
        let wdHud = watchdogActionMetalHud
        let wdCaff = watchdogActionCaffeinate
        let manualSet = manualFrozenPids
        let focusSet = focusFrozenPids
        let battAuto = batteryAutoProfileEnabled
        stateLock.unlock()

        // 4. Auto-Watchdog for games / streaming / LLM
        var activeTrigger: String? = nil
        if wdEnabled {
            for app in runningApps {
                if let name = app.localizedName, wdTriggers.contains(name) {
                    activeTrigger = name
                    break
                }
            }
        }
        let prevTrigger = autoWatchdogActiveTrigger
        autoWatchdogActiveTrigger = activeTrigger

        if activeTrigger != nil && prevTrigger == nil {
            if wdHud && !getMetalHudEnabled() {
                _ = setMetalHud(enabled: true)
                watchdogAppliedHud = true
            }
            if wdCaff && !isCaffeinateRunning() {
                _ = setCaffeinate(enabled: true, minutes: 0)
                watchdogAppliedCaff = true
            }
            if wdFocus && !isFocus8GBActive() {
                _ = toggleFocus8GB(active: true, runPurgeAfter: false)
                watchdogAppliedFocus = true
            }
        } else if activeTrigger == nil && prevTrigger != nil {
            if watchdogAppliedHud {
                _ = setMetalHud(enabled: false)
                watchdogAppliedHud = false
            }
            if watchdogAppliedCaff {
                _ = setCaffeinate(enabled: false, minutes: 0)
                watchdogAppliedCaff = false
            }
            if watchdogAppliedFocus {
                _ = toggleFocus8GB(active: false, runPurgeAfter: false)
                watchdogAppliedFocus = false
            }
        }

        // 5. Smart Eco & Battery Auto-Profile enforcement
        var desiredPaused = Set<Int32>()
        var desiredEcore = Set<Int32>()
        var desiredBattEcore = Set<Int32>()

        for app in runningApps {
            let pid = app.processIdentifier
            if pid <= 1 || pid == myPid { continue }
            guard let name = app.localizedName else { continue }
            let isWallpaper = name.localizedCaseInsensitiveContains("Dynamic Wallpaper") || name.localizedCaseInsensitiveContains("Dongtaizhuomian")

            let shouldEcoWallpaper = isWallpaper && (ecoSet.contains("Dynamic Wallpaper") || (activeTrigger != nil && wdPauseWP) || (battAuto && onBattery))
            let shouldEcoGeneral = !isWallpaper && ecoSet.contains(name)

            if shouldEcoWallpaper {
                let userViewingDesktop = (frontmostName == "Finder" || frontmostName == name)
                if !userViewingDesktop || onBattery || activeTrigger != nil {
                    desiredPaused.insert(pid)
                }
            } else if shouldEcoGeneral {
                if frontmostName != name {
                    desiredEcore.insert(pid)
                }
            } else if battAuto && onBattery && app.activationPolicy == .regular && frontmostName != name && name != "Finder" && name != "MachTune" {
                desiredBattEcore.insert(pid)
            }
        }

        // Apply Smart Eco SIGSTOP / SIGCONT transitions safely
        stateLock.lock()
        let currentlySmartPaused = smartPausedPids
        stateLock.unlock()

        for pid in desiredPaused where !currentlySmartPaused.contains(pid) && !manualSet.contains(pid) && !focusSet.contains(pid) {
            if kill(pid, SIGSTOP) == 0 {
                stateLock.lock()
                smartPausedPids.insert(pid)
                stateLock.unlock()
            }
        }
        for pid in currentlySmartPaused where !desiredPaused.contains(pid) {
            if !manualSet.contains(pid) && !focusSet.contains(pid) {
                kill(pid, SIGCONT)
            }
            stateLock.lock()
            smartPausedPids.remove(pid)
            stateLock.unlock()
        }

        // Apply Smart Eco E-core throttling transitions
        for pid in desiredEcore {
            stateLock.lock()
            let already = eCorePids.contains(pid)
            stateLock.unlock()
            if !already {
                _ = runProcess("/usr/sbin/taskpolicy", ["-b", "-p", String(pid)])
                _ = runProcess("/usr/bin/renice", ["15", "-p", String(pid)])
                stateLock.lock()
                eCorePids.insert(pid)
                stateLock.unlock()
            }
        }
        // Battery Auto-Profile E-core transitions (release immediately on AC or focus)
        stateLock.lock()
        let curBattE = batteryProfileEcorePids
        stateLock.unlock()
        for pid in desiredBattEcore where !curBattE.contains(pid) && !eCorePids.contains(pid) {
            _ = runProcess("/usr/sbin/taskpolicy", ["-b", "-p", String(pid)])
            stateLock.lock()
            batteryProfileEcorePids.insert(pid)
            stateLock.unlock()
        }
        for pid in curBattE where !desiredBattEcore.contains(pid) {
            if !eCorePids.contains(pid) {
                _ = runProcess("/usr/sbin/taskpolicy", ["-B", "-p", String(pid)])
            }
            stateLock.lock()
            batteryProfileEcorePids.remove(pid)
            stateLock.unlock()
        }

        // Restore general Smart Eco app back to normal P+E cores when brought to front
        for app in runningApps where app.localizedName == frontmostName {
            let pid = app.processIdentifier
            if ecoSet.contains(frontmostName) {
                stateLock.lock()
                let wasE = eCorePids.contains(pid)
                stateLock.unlock()
                if wasE {
                    _ = runProcess("/usr/sbin/taskpolicy", ["-B", "-p", String(pid)])
                    _ = runProcess("/usr/bin/renice", ["0", "-p", String(pid)])
                    stateLock.lock()
                    eCorePids.remove(pid)
                    stateLock.unlock()
                }
            }
        }

        // Update telemetry sparkline history & native menu bar ticker
        let cpu = sampleCpuUsage()
        let mem = sampleMemoryAndSwap()
        let gpu = sampleGPU()
        let therm = ThermalSensors.shared.sample()
        let socTemp = (therm["socMaxC"] as? Double) ?? 0.0
        let battW = (batt["battWatts"] as? Double) ?? 0.0
        let battPct = (batt["currentPct"] as? Int) ?? 0
        let swapMB = (mem["swapUsedMB"] as? Int) ?? 0

        TelemetryHistory.shared.push(
            cpuVal: cpu.user + cpu.sys,
            gpuVal: Double((gpu["utilPct"] as? Int) ?? 0),
            swapVal: swapMB,
            socVal: socTemp,
            wattsVal: battW
        )

        let stat = getStaticInfo(forceRefresh: false)
        let chipShort = (stat["chipShort"] as? String) ?? "Mac"
        onMenuBarUpdate?(
            menuBarEnabled,
            chipShort,
            cpu.user + cpu.sys,
            swapMB,
            socTemp,
            battW,
            battPct,
            isFocus8GBActive(),
            autoWatchdogEnabled,
            isAppInSmartEco("Dynamic Wallpaper"),
            isCaffeinateRunning(),
            getMetalHudEnabled()
        )
    }

    // MARK: - Audit Logging

    private func recordLog(action: String, command: String, ok: Bool, output: String) {
        let formatter = ISO8601DateFormatter()
        let entry: [String: Any] = [
            "ts": formatter.string(from: Date()),
            "action": action,
            "command": command,
            "ok": ok,
            "output": String(output.prefix(600))
        ]
        stateLock.lock()
        auditLog.insert(entry, at: 0)
        if auditLog.count > 120 {
            auditLog.removeLast(auditLog.count - 120)
        }
        stateLock.unlock()
    }

    func getAuditLog() -> [[String: Any]] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return auditLog
    }

    // MARK: - Subprocess Helpers

    @discardableResult
    private func runProcess(_ path: String, _ args: [String], timeout: TimeInterval = 8.0) -> (Int32, String, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()

        if sem.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            return (-2, "", "Timed out")
        }

        let outStr = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (proc.terminationStatus, outStr, errStr)
    }

    private func runPrivilegedShell(_ shellCommand: String, actionName: String) -> (Bool, String) {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        let (rc, out, err) = runProcess("/usr/bin/osascript", ["-e", script], timeout: 60.0)
        let ok = (rc == 0)
        let combined = ok ? (out.isEmpty ? "OK" : out) : (err.isEmpty ? out : err)
        recordLog(action: actionName, command: "sudo: " + shellCommand, ok: ok, output: combined)
        return (ok, combined)
    }

    private func shellQuote(_ s: String) -> String {
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Native Sysctl Helpers

    private func sysctlString(_ name: String) -> String {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf)
    }

    private func sysctlInt64(_ name: String) -> Int64? {
        var val: Int64 = 0
        var size = MemoryLayout<Int64>.size
        if sysctlbyname(name, &val, &size, nil, 0) == 0 {
            return val
        }
        var val32: Int32 = 0
        var size32 = MemoryLayout<Int32>.size
        if sysctlbyname(name, &val32, &size32, nil, 0) == 0 {
            return Int64(val32)
        }
        return nil
    }

    // MARK: - Native CPU, RAM, Swap, GPU, Battery, Disk

    private func sampleCpuUsage() -> (user: Double, sys: Double, idle: Double, loadAvg: [Double]) {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0

        var userPct = 0.0
        var sysPct = 0.0
        var idlePct = 100.0

        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &cpuInfo, &numCpuInfo)
        if kr == KERN_SUCCESS, let info = cpuInfo {
            var u: UInt64 = 0, s: UInt64 = 0, id: UInt64 = 0, n: UInt64 = 0
            for i in 0..<Int(numCPUs) {
                let base = i * Int(CPU_STATE_MAX)
                u += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
                s += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
                id += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
                n += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            }
            let sizeBytes = vm_size_t(numCpuInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), sizeBytes)

            if hasCpuBaseline {
                let du = Double(u &- prevUserTicks)
                let ds = Double(s &- prevSysTicks)
                let did = Double(id &- prevIdleTicks)
                let dn = Double(n &- prevNiceTicks)
                let total = max(1.0, du + ds + did + dn)
                userPct = ((du + dn) / total) * 100.0
                sysPct = (ds / total) * 100.0
                idlePct = (did / total) * 100.0
            }
            prevUserTicks = u
            prevSysTicks = s
            prevIdleTicks = id
            prevNiceTicks = n
            hasCpuBaseline = true
        }

        var loads = [Double](repeating: 0.0, count: 3)
        getloadavg(&loads, 3)
        return (
            user: (userPct * 10).rounded() / 10,
            sys: (sysPct * 10).rounded() / 10,
            idle: (idlePct * 10).rounded() / 10,
            loadAvg: loads.map { ($0 * 100).rounded() / 100 }
        )
    }

    private func sampleMemoryAndSwap() -> [String: Any] {
        let totalBytes = UInt64(max(0, sysctlInt64("hw.memsize") ?? 8589934592))
        let pageSize = UInt64(max(4096, sysctlInt64("hw.pagesize") ?? 16384))

        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }

        var activeMB = 0.0, wiredMB = 0.0, compressedMB = 0.0, freeMB = 0.0, inactiveMB = 0.0
        var swapouts: UInt64 = 0, swapins: UInt64 = 0
        if kr == KERN_SUCCESS {
            let toMB = Double(pageSize) / (1024.0 * 1024.0)
            activeMB = Double(vmStats.active_count) * toMB
            inactiveMB = Double(vmStats.inactive_count) * toMB
            wiredMB = Double(vmStats.wire_count) * toMB
            compressedMB = Double(vmStats.compressor_page_count) * toMB
            freeMB = Double(vmStats.free_count) * toMB
            swapouts = vmStats.swapouts
            swapins = vmStats.swapins

            let now = Date()
            if let prevTime = prevSwapSampleTime {
                let dt = now.timeIntervalSince(prevTime)
                if dt >= 1.0 {
                    let deltaPages = swapouts >= prevSwapouts ? (swapouts - prevSwapouts) : 0
                    lastSwapWriteMBs = (Double(deltaPages) * Double(pageSize) / (1024.0 * 1024.0)) / dt
                    prevSwapouts = swapouts
                    prevSwapSampleTime = now
                }
            } else {
                prevSwapouts = swapouts
                prevSwapSampleTime = now
            }
        }

        let totalMB = Double(totalBytes) / (1024.0 * 1024.0)
        let usedMB = min(totalMB, activeMB + wiredMB + compressedMB)

        var swapTotalMB = 0.0
        var swapUsedMB = 0.0
        let (_, swapOut, _) = runProcess("/usr/sbin/sysctl", ["-n", "vm.swapusage"])
        if let rTot = swapOut.range(of: #"total = ([0-9.]+)M"#, options: .regularExpression) {
            let s = swapOut[rTot].replacingOccurrences(of: "total = ", with: "").replacingOccurrences(of: "M", with: "")
            swapTotalMB = Double(s) ?? 0.0
        }
        if let rUsed = swapOut.range(of: #"used = ([0-9.]+)M"#, options: .regularExpression) {
            let s = swapOut[rUsed].replacingOccurrences(of: "used = ", with: "").replacingOccurrences(of: "M", with: "")
            swapUsedMB = Double(s) ?? 0.0
        }

        // Swap files in /System/Volumes/VM
        var swapFiles: [[String: Any]] = []
        let vmDir = URL(fileURLWithPath: "/System/Volumes/VM")
        if let files = try? FileManager.default.contentsOfDirectory(at: vmDir, includingPropertiesForKeys: [.fileSizeKey]) {
            for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where f.lastPathComponent.hasPrefix("swapfile") {
                let sz = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                swapFiles.append([
                    "name": f.lastPathComponent,
                    "sizeMB": Int((Double(sz) / (1024.0 * 1024.0)).rounded())
                ])
            }
        }

        // Compressor ratio & mode + boot-args
        let compIn = Double(sysctlInt64("vm.compressor_input_bytes") ?? 0)
        let compOut = Double(max(1, sysctlInt64("vm.compressor_compressed_bytes") ?? 1))
        let compRatio = compIn > 0 ? ((compIn / compOut) * 100).rounded() / 100 : 1.0
        let compMode = sysctlInt64("vm.compressor.mode") ?? 4
        let (_, bootArgsRaw, _) = runProcess("/usr/sbin/nvram", ["boot-args"])
        let bootArgs = bootArgsRaw.replacingOccurrences(of: "boot-args", with: "").trimmingCharacters(in: .whitespacesAndNewlines)

        let swapWrittenGB = (Double(swapouts) * Double(pageSize)) / (1024.0 * 1024.0 * 1024.0)
        let pressureRatio = min(1.0, max(0.0, (usedMB / max(1.0, totalMB)) * 0.65 + min(1.0, swapUsedMB / 4096.0) * 0.35))

        return [
            "totalMB": Int(totalMB.rounded()),
            "usedMB": Int(usedMB.rounded()),
            "activeMB": Int(activeMB.rounded()),
            "inactiveMB": Int(inactiveMB.rounded()),
            "wiredMB": Int(wiredMB.rounded()),
            "compressedMB": Int(compressedMB.rounded()),
            "freeMB": Int(freeMB.rounded()),
            "swapTotalMB": Int(swapTotalMB.rounded()),
            "swapUsedMB": Int(swapUsedMB.rounded()),
            "swapouts": swapouts,
            "swapins": swapins,
            "swapWrittenGB": (swapWrittenGB * 10).rounded() / 10,
            "swapWriteMBs": (lastSwapWriteMBs * 100).rounded() / 100,
            "swapFiles": swapFiles,
            "compressorRatio": compRatio,
            "compressorMode": compMode,
            "bootArgs": bootArgs,
            "pressureRatio": (pressureRatio * 1000).rounded() / 1000
        ]
    }

    private func sampleGPU() -> [String: Any] {
        var result: [String: Any] = [
            "cores": 0, "model": "Apple Silicon GPU", "utilPct": 0,
            "rendererPct": 0, "allocMB": 0, "inUseMB": 0
        ]
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOAccelerator") else { return result }
        if IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            let service = IOIteratorNext(iterator)
            if service != 0 {
                defer { IOObjectRelease(service) }
                var propsRef: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                   let dict = propsRef?.takeRetainedValue() as? [String: Any] {
                    if let cores = dict["gpu-core-count"] as? Int { result["cores"] = cores }
                    if let model = dict["model"] as? String { result["model"] = model }
                    if let perf = dict["PerformanceStatistics"] as? [String: Any] {
                        if let u = perf["Device Utilization %"] as? Int { result["utilPct"] = u }
                        if let r = perf["Renderer Utilization %"] as? Int { result["rendererPct"] = r }
                        if let a = perf["Alloc system memory"] as? NSNumber {
                            result["allocMB"] = Int((a.doubleValue / (1024.0 * 1024.0)).rounded())
                        }
                        if let iu = perf["In use system memory"] as? NSNumber {
                            result["inUseMB"] = Int((iu.doubleValue / (1024.0 * 1024.0)).rounded())
                        }
                    }
                }
            }
        }
        return result
    }

    private func sampleBattery() -> [String: Any] {
        var result: [String: Any] = [
            "present": false, "cycles": 0, "designMah": 0, "rawMaxMah": 0,
            "healthPct": 100.0, "currentPct": 0, "isCharging": false,
            "externalConnected": false, "tempC": 0.0, "battWatts": 0.0, "adapterWatts": 0.0
        ]
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("AppleSmartBattery") else { return result }
        if IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            let service = IOIteratorNext(iterator)
            if service != 0 {
                defer { IOObjectRelease(service) }
                var propsRef: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                   let dict = propsRef?.takeRetainedValue() as? [String: Any] {
                    result["present"] = true
                    let design = (dict["DesignCapacity"] as? Int) ?? 0
                    let rawMax = (dict["AppleRawMaxCapacity"] as? Int) ?? 0
                    let cycles = (dict["CycleCount"] as? Int) ?? 0
                    let cur = (dict["CurrentCapacity"] as? Int) ?? 0
                    let isChg = (dict["IsCharging"] as? Bool) ?? false
                    let ext = (dict["ExternalConnected"] as? Bool) ?? false
                    let tempRaw = (dict["Temperature"] as? Int) ?? 0
                    let voltageMv = (dict["Voltage"] as? Int) ?? 0
                    // InstantAmperage is signed 64-bit mA (negative = discharging)
                    let ampMa = (dict["InstantAmperage"] as? NSNumber)?.int64Value ?? 0
                    let battWatts = (Double(voltageMv) * Double(ampMa)) / 1_000_000.0

                    var adapterWatts = 0.0
                    if let ad = dict["AdapterDetails"] as? [String: Any] {
                        if let w = ad["Watts"] as? Int {
                            adapterWatts = Double(w)
                        } else if let av = ad["AdapterVoltage"] as? Int, let ac = ad["Current"] as? Int {
                            adapterWatts = (Double(av) * Double(ac)) / 1_000_000.0
                        }
                    }

                    let health = design > 0 ? ((Double(rawMax) / Double(design)) * 1000.0).rounded() / 10.0 : 100.0

                    result["cycles"] = cycles
                    result["designMah"] = design
                    result["rawMaxMah"] = rawMax
                    result["healthPct"] = health
                    result["currentPct"] = cur
                    result["isCharging"] = isChg
                    result["externalConnected"] = ext
                    result["tempC"] = (Double(tempRaw) / 10.0).rounded() / 10.0
                    result["battWatts"] = (battWatts * 100).rounded() / 100
                    result["adapterWatts"] = (adapterWatts * 10).rounded() / 10
                }
            }
        }
        return result
    }

    private func sampleDiskIO() -> [String: Any] {
        var readGB = 0.0
        var writtenGB = 0.0
        var iterator: io_iterator_t = 0
        if let matching = IOServiceMatching("IOBlockStorageDriver"),
           IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            while true {
                let svc = IOIteratorNext(iterator)
                if svc == 0 { break }
                defer { IOObjectRelease(svc) }
                var propsRef: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(svc, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                   let dict = propsRef?.takeRetainedValue() as? [String: Any],
                   let stats = dict["Statistics"] as? [String: Any] {
                    if let rb = stats["Bytes (Read)"] as? NSNumber {
                        readGB += rb.doubleValue / (1024.0 * 1024.0 * 1024.0)
                    }
                    if let wb = stats["Bytes (Write)"] as? NSNumber {
                        writtenGB += wb.doubleValue / (1024.0 * 1024.0 * 1024.0)
                    }
                }
            }
        }

        var freeGB = 0.0
        var totalGB = 0.0
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/") {
            if let total = attrs[.systemSize] as? NSNumber {
                totalGB = total.doubleValue / (1024.0 * 1024.0 * 1024.0)
            }
            if let free = attrs[.systemFreeSize] as? NSNumber {
                freeGB = free.doubleValue / (1024.0 * 1024.0 * 1024.0)
            }
        }

        return [
            "readGB": (readGB * 10).rounded() / 10,
            "writtenGB": (writtenGB * 10).rounded() / 10,
            "freeGB": (freeGB * 10).rounded() / 10,
            "totalGB": (totalGB * 10).rounded() / 10
        ]
    }

    // MARK: - Display & Dithering + Metal HUD

    func getDitheringDetails() -> (enabled: Bool, controllers: Int) {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("AppleCLCD2") else { return (false, 0) }
        var count = 0
        var anyEnabled = false
        if IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            while true {
                let svc = IOIteratorNext(iterator)
                if svc == 0 { break }
                defer { IOObjectRelease(svc) }
                if let val = IORegistryEntryCreateCFProperty(svc, "enableDither" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
                    count += 1
                    if let b = val as? Bool, b { anyEnabled = true }
                    else if let n = val as? NSNumber, n.boolValue { anyEnabled = true }
                }
            }
        }
        return (anyEnabled, count)
    }

    func getDitheringState() -> Bool {
        return getDitheringDetails().enabled
    }

    func setDithering(enabled: Bool, silent: Bool = false) -> (Bool, String) {
        if !silent {
            stateLock.lock()
            keepDitherOff = !enabled
            stateLock.unlock()
            saveConfig()
        }
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("AppleCLCD2") else {
            return (false, "IOServiceMatching(AppleCLCD2) failed")
        }
        var updated = 0
        var lastErr: kern_return_t = KERN_SUCCESS
        if IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            while true {
                let svc = IOIteratorNext(iterator)
                if svc == 0 { break }
                defer { IOObjectRelease(svc) }
                let cfVal: CFBoolean = enabled ? kCFBooleanTrue : kCFBooleanFalse
                let kr = IORegistryEntrySetCFProperty(svc, "enableDither" as CFString, cfVal)
                if kr == KERN_SUCCESS { updated += 1 } else { lastErr = kr }
            }
        }
        let readback = getDitheringDetails()
        let verified = (updated > 0) && (readback.enabled == enabled)
        let msg: String
        if verified {
            msg = enabled
                ? "Подтверждено в IORegistry: AppleCLCD2.enableDither = Yes (\(readback.controllers) контр.)"
                : "Подтверждено в IORegistry: AppleCLCD2.enableDither = No (\(readback.controllers) контр., удерживается после сна)"
        } else if updated > 0 {
            msg = "Драйвер AppleCLCD2 принял вызов, но регистр остался enableDither = \(readback.enabled ? "Yes" : "No")"
        } else {
            msg = "Ошибка IOKit 0x\(String(UInt32(bitPattern: lastErr), radix: 16))"
        }
        if !silent {
            recordLog(action: "Дизеринг матрицы", command: "IOKit AppleCLCD2.enableDither=\(enabled)", ok: verified, output: msg)
        }
        return (verified, msg)
    }

    func getMetalHudEnabled() -> Bool {
        let (rc, out, _) = runProcess("/bin/launchctl", ["getenv", "MTL_HUD_ENABLED"])
        return rc == 0 && (out == "1" || out.lowercased() == "true")
    }

    func setMetalHud(enabled: Bool) -> [String: Any] {
        let (rc, _, err) = enabled
            ? runProcess("/bin/launchctl", ["setenv", "MTL_HUD_ENABLED", "1"])
            : runProcess("/bin/launchctl", ["unsetenv", "MTL_HUD_ENABLED"])
        let ok = (rc == 0)
        let msg = ok
            ? (enabled ? "Metal Performance HUD включён для всех новых игр и 3D-приложений" : "Metal Performance HUD выключен")
            : err
        recordLog(action: "Metal FPS HUD", command: "launchctl \(enabled ? "setenv MTL_HUD_ENABLED 1" : "unsetenv MTL_HUD_ENABLED")", ok: ok, output: msg)
        return ["ok": ok, "message": msg, "data": getSnapshot(includeHeavy: false)]
    }

    func getDisplayInfo() -> [String: Any] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &displays, &count)

        let builtin = displays.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? CGMainDisplayID()
        let current = CGDisplayCopyDisplayMode(builtin)
        let curW = current?.width ?? 0
        let curH = current?.height ?? 0
        let curPW = current?.pixelWidth ?? 0
        let curPH = current?.pixelHeight ?? 0
        let curHz = current?.refreshRate ?? 60.0
        let curId = current?.ioDisplayModeID ?? -1

        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        var modesList: [[String: Any]] = []
        var seen = Set<String>()
        var nativePW = curPW
        var nativePH = curPH
        var maxHz = curHz
        if let allModes = CGDisplayCopyAllDisplayModes(builtin, opts) as? [CGDisplayMode] {
            if let defMode = allModes.first(where: { ($0.ioFlags & UInt32(kDisplayModeDefaultFlag)) != 0 }) {
                nativePW = defMode.pixelWidth
                nativePH = defMode.pixelHeight
            }
            for m in allModes where m.refreshRate > maxHz { maxHz = m.refreshRate }
            let nativeAspect = (curH > 0) ? (Double(curW) / Double(curH)) : (Double(max(1, nativePW)) / Double(max(1, nativePH)))
            let filtered = allModes.filter { m in
                let isHiDPI = (m.pixelWidth == m.width * 2 && m.pixelHeight == m.height * 2)
                let aspect = Double(m.width) / Double(max(1, m.height))
                return isHiDPI && m.width >= 1024 && m.width <= 2560 && abs(aspect - nativeAspect) < 0.03
            }.sorted { $0.width < $1.width }

            for m in filtered {
                let key = "\(m.width)x\(m.height)@\(m.pixelWidth)x\(m.pixelHeight)"
                if seen.contains(key) { continue }
                seen.insert(key)
                modesList.append([
                    "id": m.ioDisplayModeID, "width": m.width, "height": m.height,
                    "pixelWidth": m.pixelWidth, "pixelHeight": m.pixelHeight,
                    "refreshRate": m.refreshRate,
                    "isCurrent": (m.width == curW && m.height == curH && m.pixelWidth == curPW),
                    "isInteger2x": (m.pixelWidth == nativePW && m.pixelHeight == nativePH)
                ])
            }
        }

        let ditherInfo = getDitheringDetails()
        stateLock.lock()
        let holdOff = keepDitherOff
        stateLock.unlock()

        return [
            "displayId": builtin, "width": curW, "height": curH,
            "pixelWidth": curPW, "pixelHeight": curPH, "refreshRate": curHz,
            "maxRefreshRate": maxHz,
            "modeId": curId, "isInteger2x": (curPW == nativePW && curPH == nativePH),
            "ditherEnabled": ditherInfo.enabled,
            "ditherControllers": ditherInfo.controllers,
            "keepDitherOff": holdOff,
            "metalHudEnabled": getMetalHudEnabled(),
            "modes": modesList
        ]
    }

    func setDisplayMode(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int) -> (Bool, String) {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &displays, &count)
        let builtin = displays.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? CGMainDisplayID()

        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let allModes = CGDisplayCopyAllDisplayModes(builtin, opts) as? [CGDisplayMode],
              let target = allModes.first(where: {
                  $0.width == width && $0.height == height &&
                  $0.pixelWidth == pixelWidth && $0.pixelHeight == pixelHeight
              }) else {
            return (false, "Режим \(width)x\(height) (\(pixelWidth)x\(pixelHeight)) не найден")
        }

        var cfg: CGDisplayConfigRef?
        let e1 = CGBeginDisplayConfiguration(&cfg)
        guard e1 == .success, let config = cfg else {
            return (false, "CGBeginDisplayConfiguration failed: \(e1.rawValue)")
        }
        let e2 = CGConfigureDisplayWithDisplayMode(config, builtin, target, nil)
        let e3 = CGCompleteDisplayConfiguration(config, .permanently)
        let ok = (e2 == .success && e3 == .success)
        let msg = ok ? "Переключено на \(width)x\(height) HiDPI (буфер \(pixelWidth)x\(pixelHeight))" : "CGError \(e2.rawValue)/\(e3.rawValue)"
        recordLog(action: "Масштаб экрана", command: "CGConfigureDisplay \(width)x\(height)@\(pixelWidth)x\(pixelHeight)", ok: ok, output: msg)
        return (ok, msg)
    }

    // MARK: - Wi-Fi, AWDL, DNS & VPN Tunnels

    private func sampleNetwork() -> [String: Any] {
        let (_, awdlOut, _) = runProcess("/sbin/ifconfig", ["awdl0"])
        let awdlUp = awdlOut.contains("<UP,") || awdlOut.contains("status: active")

        let (_, summary, _) = runProcess("/usr/sbin/ipconfig", ["getsummary", "en0"])
        var ip = ""
        var router = ""
        if let r = summary.range(of: #"0 : ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)"#, options: .regularExpression) {
            ip = summary[r].replacingOccurrences(of: "0 : ", with: "")
        }
        if let r = summary.range(of: #"Router : ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)"#, options: .regularExpression) {
            router = summary[r].replacingOccurrences(of: "Router : ", with: "")
        }

        // DNS servers configured on Wi-Fi
        let (_, dnsOut, _) = runProcess("/usr/sbin/networksetup", ["-getdnsservers", "Wi-Fi"])
        let wifiDns: [String]
        if dnsOut.lowercased().contains("aren't any") || dnsOut.isEmpty {
            wifiDns = []
        } else {
            wifiDns = dnsOut.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }

        // Count active scutil resolvers
        let (_, scDns, _) = runProcess("/usr/sbin/scutil", ["--dns"])
        let resolverCount = scDns.components(separatedBy: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("resolver #") }.count

        // Active utun VPN tunnels
        let (_, ifList, _) = runProcess("/sbin/ifconfig", ["-l"])
        let utuns = ifList.split(whereSeparator: { $0.isWhitespace }).map(String.init).filter { $0.hasPrefix("utun") }
        var tunnels: [[String: Any]] = []
        for u in utuns.prefix(12) {
            let (_, uOut, _) = runProcess("/sbin/ifconfig", [u])
            var addr = ""
            if let r = uOut.range(of: #"inet ([0-9.]+)"#, options: .regularExpression) {
                addr = uOut[r].replacingOccurrences(of: "inet ", with: "")
            } else if let r6 = uOut.range(of: #"inet6 ([0-9a-f:]+)"#, options: .regularExpression) {
                addr = uOut[r6].replacingOccurrences(of: "inet6 ", with: "")
            }
            if !addr.isEmpty {
                tunnels.append(["name": u, "addr": addr])
            }
        }

        return [
            "awdlUp": awdlUp,
            "ip": ip,
            "router": router.isEmpty ? "192.168.1.1" : router,
            "wifiDns": wifiDns,
            "resolverCount": resolverCount,
            "tunnels": tunnels
        ]
    }

    func pingGateway(host: String) -> [String: Any] {
        let allowed = CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-")
        let cleanHost = host.unicodeScalars.allSatisfy { allowed.contains($0) } && !host.isEmpty ? host : "192.168.1.1"
        let (rc, out, err) = runProcess("/sbin/ping", ["-c", "8", "-i", "0.2", "-W", "1000", cleanHost], timeout: 5.0)
        var samples: [Double] = []
        for line in out.components(separatedBy: "\n") {
            if let r = line.range(of: #"time=([0-9.]+)"#, options: .regularExpression) {
                let s = line[r].replacingOccurrences(of: "time=", with: "")
                if let ms = Double(s) { samples.append(ms) }
            }
        }
        let minMs = samples.min() ?? 0
        let maxMs = samples.max() ?? 0
        let avgMs = samples.isEmpty ? 0 : samples.reduce(0, +) / Double(samples.count)
        let jitter = maxMs - minMs
        return [
            "ok": rc == 0 && !samples.isEmpty,
            "host": cleanHost,
            "samples": samples,
            "minMs": (minMs * 100).rounded() / 100,
            "avgMs": (avgMs * 100).rounded() / 100,
            "maxMs": (maxMs * 100).rounded() / 100,
            "jitterMs": (jitter * 100).rounded() / 100,
            "error": err
        ]
    }

    private func benchmarkDns() -> [String: Any] {
        let targets: [(String, String)] = [
            ("Cloudflare", "1.1.1.1"),
            ("Google", "8.8.8.8"),
            ("Quad9", "9.9.9.9"),
            ("Яндекс DNS", "77.88.8.8")
        ]
        var results: [[String: Any]] = []
        let group = DispatchGroup()
        let lock = NSLock()
        for (label, ip) in targets {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let (rc, out, _) = self.runProcess("/sbin/ping", ["-c", "3", "-i", "0.2", "-W", "1200", ip], timeout: 3.0)
                var msList: [Double] = []
                for line in out.components(separatedBy: "\n") {
                    if let r = line.range(of: #"time=([0-9.]+)"#, options: .regularExpression),
                       let v = Double(line[r].replacingOccurrences(of: "time=", with: "")) {
                        msList.append(v)
                    }
                }
                let avg = msList.isEmpty ? -1.0 : ((msList.reduce(0, +) / Double(msList.count)) * 10).rounded() / 10
                lock.lock()
                results.append(["name": label, "ip": ip, "ok": rc == 0 && !msList.isEmpty, "avgMs": avg])
                lock.unlock()
                group.leave()
            }
        }
        group.wait()
        results.sort { a, b in
            let va = (a["avgMs"] as? Double) ?? 9999
            let vb = (b["avgMs"] as? Double) ?? 9999
            return (va < 0 ? 9999 : va) < (vb < 0 ? 9999 : vb)
        }
        return ["ok": true, "data": results]
    }

    private func setDnsPreset(preset: String) -> [String: Any] {
        let servers: String
        let label: String
        switch preset {
        case "auto": servers = "empty"; label = "Авто (DHCP)"
        case "cloudflare": servers = "1.1.1.1 1.0.0.1"; label = "Cloudflare (1.1.1.1)"
        case "quad9": servers = "9.9.9.9 149.112.112.112"; label = "Quad9 (9.9.9.9)"
        case "google": servers = "8.8.8.8 8.8.4.4"; label = "Google (8.8.8.8)"
        case "yandex": servers = "77.88.8.8 77.88.8.1"; label = "Яндекс DNS (77.88.8.8)"
        default: return ["ok": false, "message": "Неизвестный DNS-пресет"]
        }
        let cmd = "/usr/sbin/networksetup -setdnsservers Wi-Fi \(servers) && /usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder"
        let (ok, msg) = runPrivilegedShell(cmd, actionName: "DNS: \(label)")
        return ["ok": ok, "message": ok ? "Установлен DNS: \(label) и очищен кэш" : msg, "data": getSnapshot(includeHeavy: false)]
    }

    private func flushDnsCache() -> [String: Any] {
        let cmd = "/usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder"
        let (ok, msg) = runPrivilegedShell(cmd, actionName: "Сброс кэша DNS")
        return ["ok": ok, "message": ok ? "Кэш DNS очищен (mDNSResponder перезагружен)" : msg, "data": getSnapshot(includeHeavy: false)]
    }

    // MARK: - Caffeinate (Stay Awake)

    func isCaffeinateRunning() -> Bool {
        return caffeinateProc?.isRunning == true
    }

    func setCaffeinate(enabled: Bool, minutes: Int) -> [String: Any] {
        if let proc = caffeinateProc, proc.isRunning {
            proc.terminate()
        }
        caffeinateProc = nil
        caffeinateEndsAt = nil

        if enabled {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            if minutes > 0 {
                let sec = min(43200, max(60, minutes * 60))
                p.arguments = ["-d", "-i", "-t", String(sec)]
                caffeinateEndsAt = Date().addingTimeInterval(TimeInterval(sec))
            } else {
                p.arguments = ["-d", "-i"]
                caffeinateEndsAt = nil
            }
            do {
                try p.run()
                caffeinateProc = p
                let label = minutes > 0 ? "Режим «Не засыпать» включён на \(minutes) мин" : "Режим «Не засыпать» включён бессрочно"
                recordLog(action: "Caffeinate", command: "caffeinate \(p.arguments?.joined(separator: " ") ?? "")", ok: true, output: label)
                return ["ok": true, "message": label, "data": getSnapshot(includeHeavy: false)]
            } catch {
                return ["ok": false, "message": error.localizedDescription]
            }
        } else {
            recordLog(action: "Caffeinate", command: "stop caffeinate", ok: true, output: "Выключено")
            return ["ok": true, "message": "Режим «Не засыпать» выключен", "data": getSnapshot(includeHeavy: false)]
        }
    }

    private func sampleCaffeinate() -> [String: Any] {
        let active = isCaffeinateRunning()
        var remMin = 0
        if active, let ends = caffeinateEndsAt {
            remMin = max(0, Int(ceil(ends.timeIntervalSinceNow / 60.0)))
        }
        return [
            "active": active,
            "remainingMin": remMin,
            "indefinite": active && caffeinateEndsAt == nil
        ]
    }

    // MARK: - Storage Caches, APFS Snapshots & Spotlight

    private func dirSizeBytes(_ url: URL) -> UInt64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               vals.isRegularFile == true, let sz = vals.fileSize {
                total += UInt64(max(0, sz))
            }
        }
        return total
    }

    private func cleanableCacheCatalog() -> [(id: String, name: String, path: URL, note: String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            ("xcode_dd", "Xcode DerivedData", home.appendingPathComponent("Library/Developer/Xcode/DerivedData"), "Временные артефакты сборок Xcode"),
            ("homebrew", "Кэш Homebrew", home.appendingPathComponent("Library/Caches/Homebrew"), "Скачанные архивы пакетов brew"),
            ("yandex_cache", "Кэш Яндекс Браузера", home.appendingPathComponent("Library/Caches/Yandex/YandexBrowser"), "Временный кэш сайтов (без куки и паролей)"),
            ("chrome_cache", "Кэш Google Chrome", home.appendingPathComponent("Library/Caches/Google/Chrome"), "Временный кэш сайтов (без куки и паролей)"),
            ("npm_cache", "Кэш npm", home.appendingPathComponent(".npm"), "Локальный кэш пакетов Node.js"),
            ("pip_uv_cache", "Кэш Python (pip / uv)", home.appendingPathComponent("Library/Caches/pip"), "Архивы wheel-пакетов Python"),
            ("uv_cache", "Кэш uv (~/.cache/uv)", home.appendingPathComponent(".cache/uv"), "Кэш менеджера uv"),
            ("user_logs", "Логи приложений (~/Library/Logs)", home.appendingPathComponent("Library/Logs"), "Накопленные диагностические журналы")
        ]
    }

    private func sampleDownloadsInstallers() -> (count: Int, sizeMB: Double, files: [URL]) {
        let fm = FileManager.default
        let dlDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        guard let items = try? fm.contentsOfDirectory(at: dlDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
            return (0, 0, [])
        }
        var matched: [URL] = []
        var bytes: UInt64 = 0
        for u in items {
            let ext = u.pathExtension.lowercased()
            if ext == "dmg" || ext == "pkg" {
                matched.append(u)
                if let sz = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    bytes += UInt64(max(0, sz))
                }
            }
        }
        let mb = ((Double(bytes) / (1024.0 * 1024.0)) * 10).rounded() / 10
        return (matched.count, mb, matched)
    }

    private func sampleHeavyFolders() -> [[String: Any]] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates: [(String, URL, String)] = [
            ("LM Studio (модели)", home.appendingPathComponent(".lmstudio/models"), "Веса локальных LLM (.gguf / MLX)"),
            ("LM Studio кэш", home.appendingPathComponent(".cache/lm-studio"), "Кэш и загруженные модели LM Studio"),
            ("Ollama (модели)", home.appendingPathComponent(".ollama/models"), "Локальные образы моделей Ollama"),
            ("PlayCover (iOS игры)", home.appendingPathComponent("Library/Containers/io.playcover.PlayCover"), "Установленные IPA-приложения и данные"),
            ("Xcode Simulators / Archives", home.appendingPathComponent("Library/Developer/Xcode/Archives"), "Архивы сборок Xcode")
        ]
        var list: [[String: Any]] = []
        for (name, url, note) in candidates where fm.fileExists(atPath: url.path) {
            let bytes = dirSizeBytes(url)
            let mb = ((Double(bytes) / (1024.0 * 1024.0)) * 10).rounded() / 10
            if mb >= 1.0 {
                list.append(["name": name, "path": url.path, "sizeMB": mb, "note": note])
            }
        }
        list.sort { ($0["sizeMB"] as? Double ?? 0) > ($1["sizeMB"] as? Double ?? 0) }
        return list
    }

    private func sampleStorageAndSpotlight() -> [String: Any] {
        let fm = FileManager.default
        var caches: [[String: Any]] = cleanableCacheCatalog().map { item in
            let bytes = dirSizeBytes(item.path)
            let mb = ((Double(bytes) / (1024.0 * 1024.0)) * 10).rounded() / 10
            return [
                "id": item.id,
                "name": item.name,
                "path": item.path.path,
                "sizeMB": mb,
                "note": item.note
            ]
        }
        let dlInst = sampleDownloadsInstallers()
        caches.append([
            "id": "downloads_dmg",
            "name": "Установщики .dmg / .pkg в Загрузках (\(dlInst.count))",
            "path": fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path,
            "sizeMB": dlInst.sizeMB,
            "note": "Устаревшие образы установщиков в ~/Downloads (переносятся в Корзину)"
        ])

        let (_, mdOut, _) = runProcess("/usr/bin/mdutil", ["-s", "/"])
        let spotlightEnabled = mdOut.lowercased().contains("indexing enabled")

        let (_, snapOut, _) = runProcess("/usr/bin/tmutil", ["listlocalsnapshots", "/"])
        let snapshots = snapOut.components(separatedBy: "\n").filter { $0.contains("com.apple.TimeMachine") }

        let home = fm.homeDirectoryForCurrentUser
        let defaultFolders = [
            home.appendingPathComponent("Desktop"),
            home.appendingPathComponent("Downloads"),
            home.appendingPathComponent("Developer"),
            home.appendingPathComponent("Projects")
        ].filter { fm.fileExists(atPath: $0.path) }

        let spotlightFolders: [[String: Any]] = defaultFolders.map { dir in
            let marker = dir.appendingPathComponent(".metadata_never_index")
            return [
                "name": dir.lastPathComponent,
                "path": dir.path,
                "excluded": fm.fileExists(atPath: marker.path)
            ]
        }

        return [
            "caches": caches,
            "heavyFolders": sampleHeavyFolders(),
            "spotlightEnabled": spotlightEnabled,
            "snapshotsCount": snapshots.count,
            "snapshots": snapshots,
            "spotlightFolders": spotlightFolders
        ]
    }

    private func cleanCaches(ids: [String]) -> [String: Any] {
        let fm = FileManager.default
        let map = Dictionary(uniqueKeysWithValues: cleanableCacheCatalog().map { ($0.id, $0) })
        var freedBytes: UInt64 = 0
        var cleanedCount = 0

        for id in ids {
            if id == "downloads_dmg" {
                let dl = sampleDownloadsInstallers()
                for fileUrl in dl.files {
                    if let sz = try? fileUrl.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        freedBytes += UInt64(max(0, sz))
                    }
                    try? fm.trashItem(at: fileUrl, resultingItemURL: nil)
                }
                if dl.count > 0 { cleanedCount += 1 }
                continue
            }
            guard let item = map[id], fm.fileExists(atPath: item.path.path) else { continue }
            freedBytes += dirSizeBytes(item.path)
            if let children = try? fm.contentsOfDirectory(at: item.path, includingPropertiesForKeys: nil) {
                for c in children {
                    try? fm.removeItem(at: c)
                }
                cleanedCount += 1
            }
        }
        let freedMB = ((Double(freedBytes) / (1024.0 * 1024.0)) * 10).rounded() / 10
        let msg = cleanedCount > 0 ? "Очищено категорий (\(cleanedCount)), освобождено ~\(freedMB) МБ" : "Выбранные кэши уже пусты"
        recordLog(action: "Очистка кэшей", command: "clean \(ids.joined(separator: ","))", ok: true, output: msg)
        return ["ok": true, "message": msg, "data": getSnapshot(includeHeavy: true)]
    }

    private func toggleSpotlightFolder(path: String, exclude: Bool) -> [String: Any] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.standardizedFileURL.path
        let dir = URL(fileURLWithPath: path).standardizedFileURL
        guard dir.path.hasPrefix(home), fm.fileExists(atPath: dir.path) else {
            return ["ok": false, "message": "Можно исключать только папки внутри домашней директории"]
        }
        let marker = dir.appendingPathComponent(".metadata_never_index")
        do {
            if exclude {
                try Data().write(to: marker)
            } else if fm.fileExists(atPath: marker.path) {
                try fm.removeItem(at: marker)
            }
            let msg = exclude ? "Папка \(dir.lastPathComponent) исключена из индексации Spotlight" : "Индексация Spotlight для \(dir.lastPathComponent) возвращена"
            recordLog(action: "Spotlight (.metadata_never_index)", command: "\(exclude ? "touch" : "rm") \(marker.path)", ok: true, output: msg)
            return ["ok": true, "message": msg, "data": getSnapshot(includeHeavy: true)]
        } catch {
            return ["ok": false, "message": error.localizedDescription]
        }
    }

    // MARK: - Swap Controls (purge + expert vm_compressor boot-args)

    private func runPurge() -> [String: Any] {
        let (ok, msg) = runPrivilegedShell("/usr/sbin/purge", actionName: "Очистка дискового кэша (purge)")
        return ["ok": ok, "message": ok ? "Файловый кэш сброшен (purge выполнен)" : msg, "data": getSnapshot(includeHeavy: false)]
    }

    private func setVmCompressorMode(mode: Int) -> [String: Any] {
        guard mode == 2 || mode == 4 else {
            return ["ok": false, "message": "Допустимы только режимы 2 (без агрессивного свопа) и 4 (стандарт)"]
        }
        let stat = getStaticInfo(forceRefresh: true)
        let sec = stat["security"] as? [String: Any]
        if (sec?["sipEnabled"] as? Bool) == true {
            return ["ok": false, "message": "Для изменения nvram boot-args нужен отключённый SIP (Recovery -> csrutil disable)"]
        }

        let (_, curRaw, _) = runProcess("/usr/sbin/nvram", ["boot-args"])
        var tokens = curRaw.replacingOccurrences(of: "boot-args", with: "")
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.hasPrefix("vm_compressor=") }

        if mode == 2 {
            tokens.append("vm_compressor=2")
        }
        let newVal = tokens.joined(separator: " ")
        let cmd = newVal.isEmpty
            ? "/usr/sbin/nvram -d boot-args"
            : "/usr/sbin/nvram boot-args=\(shellQuote(newVal))"

        let (ok, msg) = runPrivilegedShell(cmd, actionName: "Режим компрессора vm_compressor=\(mode)")
        let note = mode == 2
            ? "Записано vm_compressor=2 в NVRAM. Вступит в силу после перезагрузки (на macOS 26 ядро может игнорировать флаг)."
            : "Флаг vm_compressor убран из NVRAM (стандартный режим 4 после перезагрузки)."
        return ["ok": ok, "message": ok ? note : msg, "data": getSnapshot(includeHeavy: false)]
    }

    // MARK: - App Eco Mode, E-Cores & Freeze Controls

    func isAppInSmartEco(_ name: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return smartEcoApps.contains(name)
    }

    func setSmartEcoApp(appName: String, enabled: Bool) -> [String: Any] {
        let clean = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return ["ok": false, "message": "Не указано имя приложения"] }
        stateLock.lock()
        if enabled { smartEcoApps.insert(clean) } else { smartEcoApps.remove(clean) }
        stateLock.unlock()
        saveConfig()

        // If turning OFF Smart Eco, immediately unfreeze & restore E-cores for matching running apps
        if !enabled {
            for app in NSWorkspace.shared.runningApplications where app.localizedName == clean || (clean == "Dynamic Wallpaper" && (app.localizedName ?? "").contains("Dynamic Wallpaper")) {
                let pid = app.processIdentifier
                stateLock.lock()
                let wasSmartPaused = smartPausedPids.remove(pid) != nil
                let wasE = eCorePids.remove(pid) != nil
                stateLock.unlock()
                if wasSmartPaused { kill(pid, SIGCONT) }
                if wasE {
                    _ = runProcess("/usr/sbin/taskpolicy", ["-B", "-p", String(pid)])
                    _ = runProcess("/usr/bin/renice", ["0", "-p", String(pid)])
                }
            }
        } else {
            runAutomationTick()
        }

        let msg = enabled ? "Умный Eco-режим включён для «\(clean)»" : "Умный Eco-режим выключен для «\(clean)»"
        recordLog(action: "Умный Eco-режим", command: "smartEco[\(clean)]=\(enabled)", ok: true, output: msg)
        return ["ok": true, "message": msg, "data": getSnapshot(includeHeavy: true)]
    }

    func setProcessPowerMode(pid: Int, mode: String) -> [String: Any] {
        let p = Int32(pid)
        if p <= 1 || p == getpid() {
            return ["ok": false, "message": "Нельзя менять режим системного или текущего процесса"]
        }
        let (_, uidOut, _) = runProcess("/bin/ps", ["-o", "uid=", "-p", String(pid)])
        guard let procUid = Int(uidOut.trimmingCharacters(in: .whitespacesAndNewlines)),
              procUid == Int(getuid()) else {
            return ["ok": false, "message": "Процесс PID \(pid) не принадлежит текущему пользователю"]
        }

        switch mode {
        case "freeze":
            let ok = (kill(p, SIGSTOP) == 0)
            if ok {
                stateLock.lock()
                manualFrozenPids.insert(p)
                stateLock.unlock()
            }
            let msg = ok ? "Процесс PID \(pid) заморожен (SIGSTOP · 0% CPU/GPU)" : "Не удалось заморозить PID \(pid)"
            recordLog(action: "Заморозка процесса", command: "kill -STOP \(pid)", ok: ok, output: msg)
            return ["ok": ok, "message": msg, "data": getSnapshot(includeHeavy: true)]

        case "ecore":
            stateLock.lock()
            let wasFrozen = manualFrozenPids.remove(p) != nil || smartPausedPids.remove(p) != nil
            stateLock.unlock()
            if wasFrozen { kill(p, SIGCONT) }
            let (rc1, _, err1) = runProcess("/usr/sbin/taskpolicy", ["-b", "-p", String(pid)])
            _ = runProcess("/usr/bin/renice", ["15", "-p", String(pid)])
            let ok = (rc1 == 0)
            if ok {
                stateLock.lock()
                eCorePids.insert(p)
                stateLock.unlock()
            }
            let msg = ok ? "PID \(pid) переведён на энергоэффективные E-ядра (taskpolicy -b + nice 15)" : err1
            recordLog(action: "Перенос на E-ядра", command: "taskpolicy -b -p \(pid) && renice 15 \(pid)", ok: ok, output: msg)
            return ["ok": ok, "message": msg, "data": getSnapshot(includeHeavy: true)]

        case "normal":
            kill(p, SIGCONT)
            let (rc1, _, _) = runProcess("/usr/sbin/taskpolicy", ["-B", "-p", String(pid)])
            _ = runProcess("/usr/bin/renice", ["0", "-p", String(pid)])
            stateLock.lock()
            manualFrozenPids.remove(p)
            smartPausedPids.remove(p)
            eCorePids.remove(p)
            stateLock.unlock()
            let ok = (rc1 == 0)
            let msg = "PID \(pid) возвращён в обычный режим (P+E ядра, активен)"
            recordLog(action: "Обычный режим процесса", command: "SIGCONT + taskpolicy -B -p \(pid)", ok: ok, output: msg)
            return ["ok": ok, "message": msg, "data": getSnapshot(includeHeavy: true)]

        default:
            return ["ok": false, "message": "Неизвестный режим: \(mode)"]
        }
    }

    func setAutomationSettings(params: [String: Any]) -> [String: Any] {
        var changes: [String] = []
        stateLock.lock()
        if let wd = params["autoWatchdog"] as? Bool {
            autoWatchdogEnabled = wd
            changes.append("Авто-режим игр/стриминга: \(wd ? "вкл" : "выкл")")
        }
        if let mb = params["menuBar"] as? Bool {
            menuBarEnabled = mb
            changes.append("Иконка в меню-баре: \(mb ? "вкл" : "выкл")")
        }
        if let hfp = params["hfpGuard"] as? Bool {
            AudioGuard.shared.hfpGuardEnabled = hfp
            changes.append("Защита Bluetooth HFP: \(hfp ? "вкл" : "выкл")")
        }
        if let bp = params["batteryAutoProfile"] as? Bool {
            batteryAutoProfileEnabled = bp
            changes.append("Авто-профиль от батареи: \(bp ? "вкл" : "выкл")")
        }
        stateLock.unlock()
        saveConfig()
        runAutomationTick()
        let msg = changes.joined(separator: ", ")
        recordLog(action: "Автоматизация", command: msg, ok: true, output: "Сохранено")
        return ["ok": true, "message": msg.isEmpty ? "Сохранено" : msg, "data": getSnapshot(includeHeavy: false)]
    }

    // MARK: - v3.0 Modules: Focus 8GB, Watchdog Rules, LaunchAtLogin, Mouse, Quarantine, Ports, Apple Daemons

    func isFocus8GBActive() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return focus8GBActive
    }

    func toggleFocus8GB(active: Bool, runPurgeAfter: Bool) -> [String: Any] {
        let myUid = Int(getuid())
        let myPid = Int(getpid())

        if active {
            stateLock.lock()
            let targets = focusTargetApps
            stateLock.unlock()

            let (_, out, _) = runProcess("/bin/ps", ["-axo", "pid,uid,rss,comm"])
            var newlyFrozen = Set<Int32>()
            var totalRSSMB = 0

            for line in out.components(separatedBy: "\n").dropFirst() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let parts = trimmed.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
                guard parts.count == 4,
                      let pid = Int(parts[0]),
                      let uid = Int(parts[1]),
                      let rssKB = Double(parts[2]),
                      uid == myUid, pid > 1, pid != myPid else { continue }
                let comm = String(parts[3])
                if comm.hasPrefix("/System/") || comm.hasPrefix("/usr/") { continue }
                let matches = targets.contains(where: { t in
                    comm.localizedCaseInsensitiveContains("/\(t).app/") ||
                    URL(fileURLWithPath: comm).lastPathComponent.localizedCaseInsensitiveContains(t)
                })
                if matches {
                    let p32 = Int32(pid)
                    if kill(p32, SIGSTOP) == 0 {
                        newlyFrozen.insert(p32)
                        totalRSSMB += Int((rssKB / 1024.0).rounded())
                    }
                }
            }

            stateLock.lock()
            focusFrozenPids.formUnion(newlyFrozen)
            focus8GBActive = !focusFrozenPids.isEmpty
            focusSavedMB = totalRSSMB
            let count = focusFrozenPids.count
            stateLock.unlock()

            if runPurgeAfter && count > 0 {
                _ = runPrivilegedShell("/usr/sbin/purge", actionName: "Игровой фокус: purge")
            }

            let msg = count > 0
                ? "Игровой фокус активен: на паузе \(count) процессов (~\(totalRSSMB) МБ ОЗУ без закрытия вкладок)"
                : "Из выбранных фоновых приложений сейчас ничего не запущено"
            recordLog(action: "Игровой фокус", command: "SIGSTOP focus group (\(count))", ok: count > 0, output: msg)
            return ["ok": count > 0, "message": msg, "data": getSnapshot(includeHeavy: true)]
        } else {
            stateLock.lock()
            let toResume = focusFrozenPids
            focusFrozenPids.removeAll()
            focus8GBActive = false
            focusSavedMB = 0
            stateLock.unlock()

            for pid in toResume {
                kill(pid, SIGCONT)
            }
            let msg = "Игровой фокус выключен: разморожено \(toResume.count) процессов, все вкладки на месте"
            recordLog(action: "Игровой фокус", command: "SIGCONT focus group (\(toResume.count))", ok: true, output: msg)
            return ["ok": true, "message": msg, "data": getSnapshot(includeHeavy: true)]
        }
    }

    private func setFocusApp(appName: String, enabled: Bool) -> [String: Any] {
        let clean = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return ["ok": false, "message": "Не указано имя приложения"] }
        stateLock.lock()
        if enabled { focusTargetApps.insert(clean) } else { focusTargetApps.remove(clean) }
        stateLock.unlock()
        saveConfig()
        return ["ok": true, "message": enabled ? "«\(clean)» добавлено в Игровой фокус" : "«\(clean)» убрано из Игрового фокуса", "data": getSnapshot(includeHeavy: false)]
    }

    private func updateWatchdogRules(params: [String: Any]) -> [String: Any] {
        var addedName: String? = nil
        if (params["pickApp"] as? Bool) == true {
            DispatchQueue.main.sync {
                let panel = NSOpenPanel()
                panel.canChooseFiles = true
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                panel.directoryURL = URL(fileURLWithPath: "/Applications")
                panel.prompt = "Добавить в Auto-Watchdog"
                if panel.runModal() == .OK, let u = panel.url {
                    let base = u.deletingPathExtension().lastPathComponent
                    if !base.isEmpty { addedName = base }
                }
            }
            if addedName == nil {
                return ["ok": false, "message": "Выбор приложения отменён"]
            }
        } else if let n = params["addApp"] as? String {
            let trimmed = n.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { addedName = trimmed }
        }

        stateLock.lock()
        if let name = addedName { watchdogApps.insert(name) }
        if let rem = params["removeApp"] as? String { watchdogApps.remove(rem) }
        if let v = params["pauseWallpaper"] as? Bool { watchdogActionPauseWallpaper = v }
        if let v = params["freezeFocus"] as? Bool { watchdogActionFocus8GB = v }
        if let v = params["metalHud"] as? Bool { watchdogActionMetalHud = v }
        if let v = params["caffeinate"] as? Bool { watchdogActionCaffeinate = v }
        stateLock.unlock()
        saveConfig()
        runAutomationTick()

        let msg = addedName != nil ? "Приложение «\(addedName!)» добавлено в Auto-Watchdog" : "Правила Auto-Watchdog обновлены"
        recordLog(action: "Правила Auto-Watchdog", command: msg, ok: true, output: "OK")
        return ["ok": true, "message": msg, "data": getSnapshot(includeHeavy: false)]
    }

    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.tsifrokayf.machtune.plist")
    }

    private func isLaunchAtLoginEnabled() -> Bool {
        return FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    private func setLaunchAtLogin(enabled: Bool) -> [String: Any] {
        let fm = FileManager.default
        let url = launchAgentURL
        do {
            if enabled {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let execPath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "/Applications/MachTune.app/Contents/MacOS/MachTune"
                let plist: [String: Any] = [
                    "Label": "com.tsifrokayf.machtune",
                    "ProgramArguments": [execPath, "--background"],
                    "RunAtLoad": true,
                    "KeepAlive": false,
                    "ProcessType": "Interactive"
                ]
                let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try data.write(to: url)
                recordLog(action: "Автозапуск MachTune", command: "write \(url.path)", ok: true, output: "Включён скрытый запуск в меню-баре")
                return ["ok": true, "message": "Автозапуск в меню-баре при входе включён", "data": getSnapshot(includeHeavy: false)]
            } else {
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                }
                recordLog(action: "Автозапуск MachTune", command: "rm \(url.path)", ok: true, output: "Отключён")
                return ["ok": true, "message": "Автозапуск MachTune отключён", "data": getSnapshot(includeHeavy: false)]
            }
        } catch {
            return ["ok": false, "message": error.localizedDescription]
        }
    }

    private func sampleMouseTweaks() -> [String: Any] {
        let linear = (readDefault("-g", "com.apple.mouse.linear") ?? "0") == "1"
        let scaling = Double(readDefault("-g", "com.apple.mouse.scaling") ?? "") ?? 1.0
        let natural = (readDefault("-g", "com.apple.swipescrolldirection") ?? "1") != "0"
        return [
            "linearMouse": linear,
            "mouseScaling": (scaling * 10).rounded() / 10,
            "naturalScroll": natural
        ]
    }

    private func setMouseTweaks(params: [String: Any]) -> [String: Any] {
        var applied: [String] = []
        if let lin = params["linearMouse"] as? Bool {
            _ = runProcess("/usr/bin/defaults", ["write", "-g", "com.apple.mouse.linear", "-bool", lin ? "true" : "false"])
            applied.append("Линейная мышь: \(lin ? "вкл" : "выкл")")
        }
        if let sc = params["mouseScaling"] as? Double {
            let clamped = min(5.0, max(0.2, sc))
            _ = runProcess("/usr/bin/defaults", ["write", "-g", "com.apple.mouse.scaling", "-float", String(format: "%.2f", clamped)])
            applied.append(String(format: "Скорость мыши: %.1f", clamped))
        }
        if let nat = params["naturalScroll"] as? Bool {
            _ = runProcess("/usr/bin/defaults", ["write", "-g", "com.apple.swipescrolldirection", "-bool", nat ? "true" : "false"])
            applied.append("Естественная прокрутка: \(nat ? "вкл" : "выкл")")
        }
        let msg = applied.isEmpty ? "Без изменений" : applied.joined(separator: ", ") + " (для мыши применится после переподключения или повторного входа)"
        recordLog(action: "Настройки мыши", command: msg, ok: true, output: "OK")
        return ["ok": true, "message": msg, "data": getSnapshot(includeHeavy: false)]
    }

    private func removeAppQuarantine() -> [String: Any] {
        var selectedURL: URL? = nil
        DispatchQueue.main.sync {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.prompt = "Снять карантин macOS"
            if panel.runModal() == .OK {
                selectedURL = panel.url
            }
        }
        guard let url = selectedURL else {
            return ["ok": false, "message": "Выбор файла отменён"]
        }
        let (rc, _, err) = runProcess("/usr/bin/xattr", ["-dr", "com.apple.quarantine", url.path])
        let ok = (rc == 0)
        let msg = ok ? "Карантин com.apple.quarantine снят с «\(url.lastPathComponent)»" : (err.isEmpty ? "Ошибка xattr" : err)
        recordLog(action: "Снятие карантина", command: "xattr -dr com.apple.quarantine \(url.path)", ok: ok, output: msg)
        return ["ok": ok, "message": msg, "data": getSnapshot(includeHeavy: false)]
    }

    private func sampleListeningPorts() -> [[String: Any]] {
        let myUid = Int(getuid())
        let myUser = NSUserName()
        let (_, out, _) = runProcess("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN"])
        var seen = Set<String>()
        var ports: [[String: Any]] = []
        for line in out.components(separatedBy: "\n").dropFirst() {
            let cols = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard cols.count >= 9 else { continue }
            let cmd = cols[0]
            guard let pid = Int(cols[1]) else { continue }
            let user = cols[2]
            let endpoint = cols[8]
            let portStr = endpoint.components(separatedBy: ":").last ?? ""
            guard let port = Int(portStr) else { continue }
            let key = "\(pid):\(port)"
            if seen.contains(key) { continue }
            seen.insert(key)
            let canKill = (user == myUser) && pid != Int(getpid()) && cmd != "ControlCe" && cmd != "rapportd" && cmd != "sharingd"
            ports.append([
                "pid": pid,
                "name": cmd,
                "user": user,
                "port": port,
                "endpoint": endpoint,
                "canKill": canKill,
                "myUid": myUid
            ])
        }
        ports.sort { ($0["port"] as? Int ?? 0) < ($1["port"] as? Int ?? 0) }
        return Array(ports.prefix(24))
    }

    private func sampleAppleDaemons() -> [[String: Any]] {
        let watched: [(String, String)] = [
            ("photoanalysisd", "Анализ лиц и сцен в приложении Фото"),
            ("mediaanalysisd", "Индексация видео и Live Text"),
            ("mds_stores", "Запись индексов Spotlight на SSD"),
            ("triald", "Фоновые A/B-эксперименты Apple"),
            ("cloudd", "Фоновая синхронизация iCloud")
        ]
        let myUid = Int(getuid())
        let (_, out, _) = runProcess("/bin/ps", ["-axo", "pid,uid,rss,%cpu,comm"])
        stateLock.lock()
        let ec = eCorePids
        stateLock.unlock()

        var found: [String: [String: Any]] = [:]
        for line in out.components(separatedBy: "\n").dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(maxSplits: 4, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard parts.count == 5,
                  let pid = Int(parts[0]),
                  let uid = Int(parts[1]),
                  let rssKB = Double(parts[2]),
                  let cpu = Double(parts[3]) else { continue }
            let base = URL(fileURLWithPath: String(parts[4])).lastPathComponent
            if let entry = watched.first(where: { $0.0 == base }) {
                found[base] = [
                    "name": base,
                    "desc": entry.1,
                    "pid": pid,
                    "running": true,
                    "canThrottle": uid == myUid,
                    "rssMB": Int((rssKB / 1024.0).rounded()),
                    "cpuPct": (cpu * 10).rounded() / 10,
                    "throttled": ec.contains(Int32(pid))
                ]
            }
        }
        return watched.map { name, desc in
            found[name] ?? [
                "name": name, "desc": desc, "pid": 0, "running": false,
                "canThrottle": false, "rssMB": 0, "cpuPct": 0.0, "throttled": false
            ]
        }
    }

    private func throttleAppleDaemons() -> [String: Any] {
        let daemons = sampleAppleDaemons()
        var count = 0
        for d in daemons {
            guard (d["running"] as? Bool) == true,
                  (d["canThrottle"] as? Bool) == true,
                  let pid = d["pid"] as? Int, pid > 1 else { continue }
            let (rc, _, _) = runProcess("/usr/sbin/taskpolicy", ["-b", "-p", String(pid)])
            _ = runProcess("/usr/bin/renice", ["20", "-p", String(pid)])
            if rc == 0 {
                stateLock.lock()
                eCorePids.insert(Int32(pid))
                stateLock.unlock()
                count += 1
            }
        }
        let msg = count > 0
            ? "Переведено на E-ядра (nice 20) фоновых служб Apple: \(count)"
            : "Запущенных пользовательских демонов Apple для приглушения сейчас нет"
        recordLog(action: "Приглушить службы Apple", command: "taskpolicy -b + renice 20 (\(count))", ok: true, output: msg)
        return ["ok": true, "message": msg, "data": getSnapshot(includeHeavy: true)]
    }

    private func revealPathInFinder(path: String) -> [String: Any] {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let target = URL(fileURLWithPath: path).standardizedFileURL
        guard target.path.hasPrefix(home), FileManager.default.fileExists(atPath: target.path) else {
            return ["ok": false, "message": "Папка недоступна"]
        }
        DispatchQueue.main.async {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: target.path)
        }
        return ["ok": true, "message": "Открыто в Finder: \(target.lastPathComponent)"]
    }

    private func openExternalURL(urlStr: String) -> [String: Any] {
        let exactAllowed: Set<String> = [
            "https://github.com/Tsifrokayf",
            "https://github.com/Tsifrokayf/MachTune",
            "https://github.com/Tsifrokayf/MachTune/releases",
            "https://pay.cloudtips.ru/p/d783fec6"
        ]
        let isReleasePage = urlStr.hasPrefix("https://github.com/Tsifrokayf/MachTune/releases/tag/")
        guard (exactAllowed.contains(urlStr) || isReleasePage), let u = URL(string: urlStr) else {
            return ["ok": false, "message": "Ссылка не в списке разрешённых"]
        }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(u)
        }
        return ["ok": true, "message": "Открыто в браузере"]
    }

    // MARK: - Kernel Sysctl, UI Defaults, pmset

    private func readDefault(_ domain: String, _ key: String, currentHost: Bool = false) -> String? {
        var args: [String] = []
        if currentHost { args.append("-currentHost") }
        args += ["read", domain, key]
        let (rc, out, _) = runProcess("/usr/bin/defaults", args)
        return rc == 0 ? out : nil
    }

    private func sampleUiDefaults() -> [String: Any] {
        let dockTime = Double(readDefault("com.apple.dock", "autohide-time-modifier") ?? "") ?? 0.5
        let exposeDur = Double(readDefault("com.apple.dock", "expose-animation-duration") ?? "") ?? 0.35
        let launchAnim = (readDefault("com.apple.dock", "launchanim") ?? "1") != "0"
        let minEffect = readDefault("com.apple.dock", "mineffect") ?? "genie"
        let winAnim = (readDefault("-g", "NSAutomaticWindowAnimationsEnabled") ?? "1") != "0"
        let finderAnim = (readDefault("com.apple.finder", "DisableAllAnimations") ?? "0") == "1"
        let keyRepeat = Int(readDefault("-g", "KeyRepeat") ?? "") ?? 6
        let initKeyRepeat = Int(readDefault("-g", "InitialKeyRepeat") ?? "") ?? 25
        let fontSmoothing = Int(readDefault("-g", "AppleFontSmoothing", currentHost: true) ?? "") ?? -1

        return [
            "fastDock": (dockTime <= 0.15 && exposeDur <= 0.15 && !launchAnim && minEffect == "scale"),
            "fastWindows": (!winAnim && finderAnim),
            "fastKeyboard": (keyRepeat <= 2 && initKeyRepeat <= 15),
            "crispFonts": (fontSmoothing == 0),
            "raw": [
                "dockTime": dockTime, "exposeDur": exposeDur,
                "keyRepeat": keyRepeat, "initKeyRepeat": initKeyRepeat,
                "fontSmoothing": fontSmoothing
            ]
        ]
    }

    private func sampleKernelSysctl() -> [String: Any] {
        return [
            "gpuWiredLimitMB": sysctlInt64("iogpu.wired_limit_mb") ?? 0,
            "lowpriThrottle": (sysctlInt64("debug.lowpri_throttle_enabled") ?? 1) != 0,
            "tcpAutoRcvBufMax": sysctlInt64("net.inet.tcp.autorcvbufmax") ?? 4194304,
            "tcpAutoSndBufMax": sysctlInt64("net.inet.tcp.autosndbufmax") ?? 4194304,
            "tcpDelayedAck": sysctlInt64("net.inet.tcp.delayed_ack") ?? 3,
            "somaxconn": sysctlInt64("kern.ipc.somaxconn") ?? 128
        ]
    }

    private func samplePmset() -> [String: Any] {
        let (_, out, _) = runProcess("/usr/bin/pmset", ["-g", "custom"])
        var powernap = 1, tcpkeepalive = 1, hibernatemode = 3, lowpowermode = 0
        for line in out.components(separatedBy: "\n") {
            let parts = line.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0.isWhitespace })
            if parts.count >= 2, let val = Int(parts[1]) {
                switch String(parts[0]) {
                case "powernap": powernap = val
                case "tcpkeepalive": tcpkeepalive = val
                case "hibernatemode": hibernatemode = val
                case "lowpowermode": lowpowermode = val
                default: break
                }
            }
        }
        return [
            "powernap": powernap != 0,
            "tcpkeepalive": tcpkeepalive != 0,
            "hibernatemode": hibernatemode,
            "lowpowermode": lowpowermode != 0
        ]
    }

    // MARK: - Processes & Startup Agents

    private func sampleProcesses() -> [[String: Any]] {
        let myUid = Int(getuid())
        let myPid = Int(getpid())
        let (_, out, _) = runProcess("/bin/ps", ["-axo", "pid,uid,state,rss,%cpu,comm"])
        var list: [[String: Any]] = []
        let heavyWatchlist = ["Dynamic Wallpaper", "FullScreenFixer", "CCleaner", "Memory Booster", "Adobe"]

        stateLock.lock()
        let fz = manualFrozenPids
        let sp = smartPausedPids
        let ec = eCorePids
        let ecoNames = smartEcoApps
        stateLock.unlock()

        for line in out.components(separatedBy: "\n").dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 5, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard parts.count == 6,
                  let pid = Int(parts[0]),
                  let uid = Int(parts[1]),
                  let rssKB = Double(parts[3]),
                  let cpu = Double(parts[4]) else { continue }
            let pState = String(parts[2])
            let fullPath = String(parts[5])
            let name = URL(fileURLWithPath: fullPath).lastPathComponent
            let isSystem = fullPath.hasPrefix("/System/") || fullPath.hasPrefix("/usr/") || fullPath.hasPrefix("/sbin/") || uid == 0
            let canQuit = (uid == myUid) && !isSystem && pid != myPid && name != "WindowServer" && name != "Finder" && name != "Dock"
            let flagged = heavyWatchlist.contains(where: { fullPath.localizedCaseInsensitiveContains($0) }) || (cpu > 15.0 && canQuit)

            let pid32 = Int32(pid)
            let isFrozen = fz.contains(pid32) || sp.contains(pid32) || pState.contains("T")
            let powerMode: String = isFrozen ? "freeze" : (ec.contains(pid32) ? "ecore" : "normal")

            list.append([
                "pid": pid,
                "uid": uid,
                "name": name,
                "path": fullPath,
                "rssMB": Int((rssKB / 1024.0).rounded()),
                "cpuPct": (cpu * 10).rounded() / 10,
                "isSystem": isSystem,
                "canQuit": canQuit,
                "flagged": flagged,
                "powerMode": powerMode,
                "smartEco": ecoNames.contains(name)
            ])
        }

        list.sort { a, b in
            let scoreA = Double(a["rssMB"] as? Int ?? 0) + (a["cpuPct"] as? Double ?? 0) * 28.0 + ((a["powerMode"] as? String ?? "normal") != "normal" ? 500.0 : 0.0)
            let scoreB = Double(b["rssMB"] as? Int ?? 0) + (b["cpuPct"] as? Double ?? 0) * 28.0 + ((b["powerMode"] as? String ?? "normal") != "normal" ? 500.0 : 0.0)
            return scoreA > scoreB
        }
        return Array(list.prefix(30))
    }

    private func sampleGuiAppsForEco() -> [[String: Any]] {
        let myPid = getpid()
        stateLock.lock()
        let ecoSet = smartEcoApps
        let sp = smartPausedPids
        let fz = manualFrozenPids
        let ec = eCorePids
        stateLock.unlock()

        var out: [[String: Any]] = []
        var seen = Set<String>()
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard pid > 1, pid != myPid, let name = app.localizedName, !name.isEmpty else { continue }
            if app.bundleURL?.path.hasPrefix("/System/") == true { continue }
            if seen.contains(name) { continue }
            seen.insert(name)
            let isWP = name.localizedCaseInsensitiveContains("Dynamic Wallpaper")
            out.append([
                "name": name,
                "pid": Int(pid),
                "isWallpaper": isWP,
                "smartEco": ecoSet.contains(name) || (isWP && ecoSet.contains("Dynamic Wallpaper")),
                "paused": sp.contains(pid) || fz.contains(pid),
                "ecore": ec.contains(pid)
            ])
        }
        out.sort { a, b in
            let wa = (a["isWallpaper"] as? Bool == true) ? 0 : ((a["smartEco"] as? Bool == true) ? 1 : 2)
            let wb = (b["isWallpaper"] as? Bool == true) ? 0 : ((b["smartEco"] as? Bool == true) ? 1 : 2)
            if wa != wb { return wa < wb }
            return (a["name"] as? String ?? "") < (b["name"] as? String ?? "")
        }
        return out
    }

    private func categorizeAgent(_ label: String) -> (category: String, recommendedDisable: Bool, note: String) {
        let low = label.lowercased()
        if low.contains("ccleaner") || low.contains("piriform") {
            return ("Очистка/Мусор", true, "Постоянный фоновый монитор, лишняя нагрузка на ОЗУ")
        }
        if low.contains("adobe") || low.contains("armdc") {
            return ("Adobe", true, "Фоновый сервис Adobe Creative Cloud / Acrobat")
        }
        if low.contains("google.keystone") || low.contains("googleupdater") || low.contains("microsoft.autoupdate") || low.contains("microsoft.update") {
            return ("Апдейтер", true, "Автообновление, можно обновлять вручную")
        }
        if low.contains("bluestacks") || low.contains("o+connect") || low.contains("oplus") {
            return ("Остаток", true, "Хвост от удалённой или редкой программы")
        }
        if low.contains("zapret") || low.contains("happ") || low.contains("shimo") || low.contains("tailscale") || low.contains("speedify") || low.contains("karing") || low.contains("proxy") {
            return ("Сеть/VPN", false, "Сетевой сервис или прокси")
        }
        if low.contains("virtualdesktop") || low.contains("steam") || low.contains("valve") {
            return ("Стриминг/Игры", false, "Игровой или стриминговый сервис")
        }
        return ("Фон", false, "Сторонний фоновый агент")
    }

    private func sampleStartupItems() -> [String: Any] {
        let fm = FileManager.default
        let (_, lctlOut, _) = runProcess("/bin/launchctl", ["list"])
        var runningLabels = Set<String>()
        for line in lctlOut.components(separatedBy: "\n").dropFirst() {
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            if parts.count >= 3, parts[0] != "-" { runningLabels.insert(String(parts[2])) }
        }

        var agents: [[String: Any]] = []
        let scanDirs: [(String, URL, Bool)] = [
            ("user-agent", fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents"), false),
            ("system-agent", URL(fileURLWithPath: "/Library/LaunchAgents"), true),
            ("system-daemon", URL(fileURLWithPath: "/Library/LaunchDaemons"), true),
        ]

        for (scope, dir, needsRoot) in scanDirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "plist" {
                let label = file.deletingPathExtension().lastPathComponent
                let cat = categorizeAgent(label)
                agents.append([
                    "id": "\(scope):\(file.lastPathComponent)", "label": label,
                    "filename": file.lastPathComponent, "path": file.path, "scope": scope,
                    "needsRoot": needsRoot, "enabled": true, "running": runningLabels.contains(label),
                    "category": cat.category, "recommendedDisable": cat.recommendedDisable, "note": cat.note
                ])
            }
        }

        if let disabledFiles = try? fm.contentsOfDirectory(at: disabledAgentsDir, includingPropertiesForKeys: nil) {
            for file in disabledFiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "plist" {
                let parts = file.lastPathComponent.split(separator: "__", maxSplits: 1)
                let scope = parts.count == 2 ? String(parts[0]) : "user-agent"
                let origName = parts.count == 2 ? String(parts[1]) : file.lastPathComponent
                let label = (origName as NSString).deletingPathExtension
                let cat = categorizeAgent(label)
                agents.append([
                    "id": "\(scope):\(origName)", "label": label, "filename": origName,
                    "path": file.path, "scope": scope, "needsRoot": scope != "user-agent",
                    "enabled": false, "running": false, "category": cat.category,
                    "recommendedDisable": cat.recommendedDisable, "note": "Отключено через MachTune (можно вернуть)"
                ])
            }
        }

        var kexts: [[String: Any]] = []
        if let kfiles = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: "/Library/Extensions"), includingPropertiesForKeys: nil) {
            for f in kfiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where f.pathExtension == "kext" {
                kexts.append(["name": f.lastPathComponent, "path": f.path, "loaded": false, "quarantined": false])
            }
        }
        if let qfiles = try? fm.contentsOfDirectory(at: disabledKextsDir, includingPropertiesForKeys: nil) {
            for f in qfiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where f.pathExtension == "kext" {
                kexts.append(["name": f.lastPathComponent, "path": f.path, "loaded": false, "quarantined": true])
            }
        }

        var sysExts: [[String: Any]] = []
        let (_, sysextOut, _) = runProcess("/usr/bin/systemextensionsctl", ["list"])
        var curType = "Extension"
        for line in sysextOut.components(separatedBy: "\n") {
            if line.hasPrefix("--- ") {
                curType = line.replacingOccurrences(of: "--- ", with: "").components(separatedBy: " (").first ?? "Extension"
            } else if line.contains("[activated enabled]") {
                let cols = line.split(whereSeparator: { $0 == "\t" })
                if cols.count >= 5 {
                    sysExts.append([
                        "type": curType,
                        "teamID": String(cols[2]).trimmingCharacters(in: .whitespaces),
                        "bundleID": String(cols[3]).trimmingCharacters(in: .whitespaces),
                        "name": String(cols[4]).trimmingCharacters(in: .whitespaces)
                    ])
                }
            }
        }

        return ["agents": agents, "kexts": kexts, "systemExtensions": sysExts]
    }

    // MARK: - Static Hardware & Security Info

    private func getStaticInfo(forceRefresh: Bool = false) -> [String: Any] {
        if !forceRefresh, let cached = cachedStaticInfo { return cached }

        let (_, osVer, _) = runProcess("/usr/bin/sw_vers", ["-productVersion"])
        let (_, osBuild, _) = runProcess("/usr/bin/sw_vers", ["-buildVersion"])
        let (_, csrOut, _) = runProcess("/usr/bin/csrutil", ["status"])
        let (_, ssvOut, _) = runProcess("/usr/bin/csrutil", ["authenticated-root", "status"])
        let (_, spctlOut, spctlErr) = runProcess("/usr/sbin/spctl", ["--status"])
        let (_, fvOut, _) = runProcess("/usr/bin/fdesetup", ["status"])
        let (_, diskInfo, _) = runProcess("/usr/sbin/diskutil", ["info", "disk0"])

        var ssdModel = "Apple Fabric NVMe"
        for line in diskInfo.components(separatedBy: "\n") where line.contains("Device / Media Name:") {
            ssdModel = line.components(separatedBy: ":").dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
            break
        }

        let spctlCombined = spctlOut + " " + spctlErr
        let chipFull = sysctlString("machdep.cpu.brand_string")
        let chipShort: String
        if chipFull.hasPrefix("Apple ") {
            chipShort = String(chipFull.dropFirst("Apple ".count)).trimmingCharacters(in: .whitespaces)
        } else if !chipFull.isEmpty {
            chipShort = chipFull
        } else {
            chipShort = "Mac"
        }
        let info: [String: Any] = [
            "model": sysctlString("hw.model"),
            "chip": chipFull.isEmpty ? "Apple Silicon" : chipFull,
            "chipShort": chipShort,
            "pCores": sysctlInt64("hw.perflevel0.physicalcpu") ?? 4,
            "eCores": sysctlInt64("hw.perflevel1.physicalcpu") ?? 4,
            "ramGB": Int(((Double(sysctlInt64("hw.memsize") ?? 8589934592)) / (1024.0 * 1024.0 * 1024.0)).rounded()),
            "ssdModel": ssdModel,
            "osVersion": osVer,
            "osBuild": osBuild,
            "security": [
                "sipEnabled": csrOut.lowercased().contains("enabled"),
                "ssvEnabled": ssvOut.lowercased().contains("enabled"),
                "gatekeeperEnabled": spctlCombined.lowercased().contains("enabled"),
                "fileVaultOn": fvOut.lowercased().contains("is on")
            ]
        ]
        cachedStaticInfo = info
        return info
    }

    // MARK: - Backup & Full Snapshot

    private func ensureInitialBackup() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: backupURL.path) else { return }
        let disp = getDisplayInfo()
        let ui = sampleUiDefaults()
        let snap: [String: Any] = [
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "display": [
                "width": disp["width"] ?? 1500, "height": disp["height"] ?? 975,
                "pixelWidth": disp["pixelWidth"] ?? 3000, "pixelHeight": disp["pixelHeight"] ?? 1950,
                "ditherEnabled": disp["ditherEnabled"] ?? false
            ],
            "uiRaw": ui["raw"] ?? [:]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: snap, options: [.prettyPrinted]) {
            try? data.write(to: backupURL)
        }
    }

    func getSnapshot(includeHeavy: Bool = true) -> [String: Any] {
        let cpu = sampleCpuUsage()
        let mem = sampleMemoryAndSwap()
        let gpu = sampleGPU()
        let batt = sampleBattery()
        let disk = sampleDiskIO()
        let net = sampleNetwork()
        let disp = getDisplayInfo()
        let stat = getStaticInfo(forceRefresh: false)

        stateLock.lock()
        let ecoApps = Array(smartEcoApps).sorted()
        let frozenCount = manualFrozenPids.union(smartPausedPids).union(focusFrozenPids).count
        let eCoreCount = eCorePids.union(batteryProfileEcorePids).count
        let fActive = focus8GBActive
        let fCount = focusFrozenPids.count
        let fSaved = focusSavedMB
        let fTargets = Array(focusTargetApps).sorted()
        let wdApps = Array(watchdogApps).sorted()
        let wdActions: [String: Any] = [
            "pauseWallpaper": watchdogActionPauseWallpaper,
            "freezeFocus": watchdogActionFocus8GB,
            "metalHud": watchdogActionMetalHud,
            "caffeinate": watchdogActionCaffeinate
        ]
        let battAuto = batteryAutoProfileEnabled
        stateLock.unlock()

        let thermal = ThermalSensors.shared.sample()
        let wifiRadio = HardwareProbes.sampleWifiRadio()

        var snap: [String: Any] = [
            "hardware": stat,
            "cpu": [
                "user": cpu.user, "sys": cpu.sys, "idle": cpu.idle,
                "total": ((cpu.user + cpu.sys) * 10).rounded() / 10,
                "loadAvg": cpu.loadAvg
            ],
            "memory": mem,
            "gpu": gpu,
            "battery": batt,
            "disk": disk,
            "thermal": thermal,
            "history": TelemetryHistory.shared.snapshot(),
            "network": net,
            "wifiRadio": wifiRadio,
            "display": disp,
            "mouse": sampleMouseTweaks(),
            "audio": AudioGuard.shared.getState(),
            "caffeinate": sampleCaffeinate(),
            "focus8GB": [
                "active": fActive,
                "frozenCount": fCount,
                "savedMB": fSaved,
                "targetApps": fTargets
            ],
            "watchdog": [
                "enabled": autoWatchdogEnabled,
                "activeTrigger": autoWatchdogActiveTrigger ?? "",
                "apps": wdApps,
                "actions": wdActions
            ],
            "automation": [
                "autoWatchdog": autoWatchdogEnabled,
                "activeTrigger": autoWatchdogActiveTrigger ?? "",
                "menuBar": menuBarEnabled,
                "launchAtLogin": isLaunchAtLoginEnabled(),
                "batteryAutoProfile": battAuto,
                "smartEcoApps": ecoApps,
                "frozenCount": frozenCount,
                "eCoreCount": eCoreCount
            ],
            "uiDefaults": sampleUiDefaults(),
            "kernelSysctl": sampleKernelSysctl(),
            "pmset": samplePmset(),
            "author": [
                "name": "Tsifrokayf",
                "version": AppUpdater.shared.currentVersion,
                "githubUrl": "https://github.com/Tsifrokayf/MachTune",
                "profileUrl": "https://github.com/Tsifrokayf",
                "donateUrl": "https://pay.cloudtips.ru/p/d783fec6",
                "donateProvider": "CloudTips"
            ],
            "updater": AppUpdater.shared.getState(),
            "hasBackup": FileManager.default.fileExists(atPath: backupURL.path),
            "auditLog": getAuditLog()
        ]

        if includeHeavy {
            snap["processes"] = sampleProcesses()
            snap["guiApps"] = sampleGuiAppsForEco()
            snap["startup"] = sampleStartupItems()
            snap["storage"] = sampleStorageAndSpotlight()
            snap["ssdSmart"] = HardwareProbes.sampleNvmeSmart()
            snap["listeningPorts"] = sampleListeningPorts()
            snap["appleDaemons"] = sampleAppleDaemons()
        }
        return snap
    }

    // MARK: - RPC Router

    func handleRPC(method: String, params: [String: Any]) -> [String: Any] {
        switch method {
        case "getSnapshot":
            return ["ok": true, "data": getSnapshot(includeHeavy: (params["heavy"] as? Bool) ?? true)]

        case "setDisplayMode":
            let (ok, msg) = setDisplayMode(
                width: params["width"] as? Int ?? 1500,
                height: params["height"] as? Int ?? 975,
                pixelWidth: params["pixelWidth"] as? Int ?? 3000,
                pixelHeight: params["pixelHeight"] as? Int ?? 1950
            )
            return ["ok": ok, "message": msg, "data": getSnapshot(includeHeavy: false)]

        case "setDithering":
            let (ok, msg) = setDithering(enabled: params["enabled"] as? Bool ?? false)
            return ["ok": ok, "message": msg, "data": getSnapshot(includeHeavy: false)]

        case "setMetalHud":
            return setMetalHud(enabled: params["enabled"] as? Bool ?? false)

        case "setUiTweaks":
            return applyUiTweaks(params: params)

        case "quitProcess":
            guard let pid = params["pid"] as? Int else { return ["ok": false, "message": "Не указан PID"] }
            return quitUserProcess(pid: pid, force: (params["force"] as? Bool) ?? false)

        case "setProcessPowerMode":
            guard let pid = params["pid"] as? Int, let mode = params["mode"] as? String else {
                return ["ok": false, "message": "Не указан PID или режим"]
            }
            return setProcessPowerMode(pid: pid, mode: mode)

        case "setSmartEcoApp":
            guard let name = params["appName"] as? String, let en = params["enabled"] as? Bool else {
                return ["ok": false, "message": "Не указано имя приложения"]
            }
            return setSmartEcoApp(appName: name, enabled: en)

        case "unfreezeAll":
            cleanupBeforeExit()
            recordLog(action: "Разморозить все", command: "SIGCONT + taskpolicy -B (all)", ok: true, output: "Все процессы возвращены в обычный режим")
            return ["ok": true, "message": "Все замороженные и Eco-процессы возвращены в обычный режим", "data": getSnapshot(includeHeavy: true)]

        case "runPurge":
            return runPurge()

        case "setVmCompressorMode":
            return setVmCompressorMode(mode: params["mode"] as? Int ?? 4)

        case "toggleAgent":
            return toggleLaunchAgent(params: params)

        case "disableRecommendedAgents":
            return disableRecommendedAgents()

        case "toggleKext":
            return toggleLegacyKext(params: params)

        case "setAwdl":
            let up = params["up"] as? Bool ?? true
            let (ok, msg) = runPrivilegedShell("/sbin/ifconfig awdl0 \(up ? "up" : "down")", actionName: up ? "Включить awdl0" : "Отключить awdl0")
            return ["ok": ok, "message": ok ? (up ? "Интерфейс awdl0 включён" : "Интерфейс awdl0 отключён (стриминг без джиттера)") : msg, "data": getSnapshot(includeHeavy: false)]

        case "pingGateway":
            return ["ok": true, "data": pingGateway(host: params["host"] as? String ?? "192.168.1.1")]

        case "setDnsPreset":
            return setDnsPreset(preset: params["preset"] as? String ?? "auto")

        case "flushDnsCache":
            return flushDnsCache()

        case "benchmarkDns":
            return benchmarkDns()

        case "setCaffeinate":
            return setCaffeinate(enabled: params["enabled"] as? Bool ?? false, minutes: params["minutes"] as? Int ?? 0)

        case "setLowPowerMode":
            let en = params["enabled"] as? Bool ?? false
            let (ok, msg) = runPrivilegedShell("/usr/bin/pmset -a lowpowermode \(en ? 1 : 0)", actionName: "Режим энергосбережения")
            return ["ok": ok, "message": ok ? (en ? "Режим энергосбережения включён" : "Режим энергосбережения выключен") : msg, "data": getSnapshot(includeHeavy: false)]

        case "setAudioInput":
            guard let id = params["deviceId"] as? Int else { return ["ok": false, "message": "Не указан ID устройства"] }
            let ok = AudioGuard.shared.setDefaultInputDevice(AudioDeviceID(id))
            recordLog(action: "Микрофон по умолчанию", command: "CoreAudio setDefaultInput(\(id))", ok: ok, output: ok ? "OK" : "Error")
            return ["ok": ok, "message": ok ? "Микрофон по умолчанию переключён" : "Не удалось переключить микрофон", "data": getSnapshot(includeHeavy: false)]

        case "setAutomation":
            return setAutomationSettings(params: params)

        case "toggleFocus8GB":
            return toggleFocus8GB(
                active: params["active"] as? Bool ?? !isFocus8GBActive(),
                runPurgeAfter: params["runPurge"] as? Bool ?? false
            )

        case "setFocusApp":
            return setFocusApp(
                appName: params["appName"] as? String ?? "",
                enabled: params["enabled"] as? Bool ?? true
            )

        case "updateWatchdogRules":
            return updateWatchdogRules(params: params)

        case "setLaunchAtLogin":
            return setLaunchAtLogin(enabled: params["enabled"] as? Bool ?? false)

        case "setMouseTweaks":
            return setMouseTweaks(params: params)

        case "removeAppQuarantine":
            return removeAppQuarantine()

        case "throttleAppleDaemons":
            return throttleAppleDaemons()

        case "revealPathInFinder":
            return revealPathInFinder(path: params["path"] as? String ?? "")

        case "openExternalURL":
            return openExternalURL(urlStr: params["url"] as? String ?? "")

        case "checkUpdates":
            let (ok, msg) = AppUpdater.shared.checkForUpdates(manual: true)
            recordLog(action: "Проверка обновлений", command: "GET api.github.com/repos/Tsifrokayf/MachTune/releases/latest", ok: ok, output: msg)
            return ["ok": ok, "message": msg, "data": getSnapshot(includeHeavy: false)]

        case "installUpdate":
            let (ok, msg) = AppUpdater.shared.installAvailableUpdate()
            recordLog(action: "Установка обновления", command: "GitHub Releases self-update", ok: ok, output: msg)
            return ["ok": ok, "message": msg, "data": getSnapshot(includeHeavy: false)]

        case "cleanCaches":
            let ids = params["ids"] as? [String] ?? []
            return cleanCaches(ids: ids)

        case "thinSnapshots":
            let (ok, msg) = runPrivilegedShell("/usr/bin/tmutil thinlocalsnapshots / 10000000000 4", actionName: "Очистка локальных снимков APFS")
            return ["ok": ok, "message": ok ? "Локальные снимки APFS очищены" : msg, "data": getSnapshot(includeHeavy: true)]

        case "toggleSpotlightFolder":
            guard let path = params["path"] as? String, let ex = params["exclude"] as? Bool else {
                return ["ok": false, "message": "Не указан путь"]
            }
            return toggleSpotlightFolder(path: path, exclude: ex)

        case "pickSpotlightExcludeFolder":
            var selectedPath: String? = nil
            DispatchQueue.main.sync {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.prompt = "Исключить из Spotlight"
                if panel.runModal() == .OK {
                    selectedPath = panel.url?.path
                }
            }
            guard let p = selectedPath else { return ["ok": false, "message": "Выбор папки отменён"] }
            return toggleSpotlightFolder(path: p, exclude: true)

        case "setSpotlightGlobal":
            let en = params["enabled"] as? Bool ?? true
            let (ok, msg) = runPrivilegedShell("/usr/bin/mdutil -i \(en ? "on" : "off") /", actionName: "Spotlight глобально")
            return ["ok": ok, "message": ok ? (en ? "Индексация Spotlight включена" : "Индексация Spotlight приостановлена") : msg, "data": getSnapshot(includeHeavy: true)]

        case "applyKernelBatch":
            return applyKernelBatch(params: params)

        case "applyPreset":
            return applyPreset(name: params["preset"] as? String ?? "")

        case "revertPreset":
            return revertPreset(name: params["preset"] as? String ?? "")

        case "rollbackAll":
            return rollbackAll()

        case "openSystemSettings":
            let pane = params["pane"] as? String ?? "extensions"
            let urlStr: String
            switch pane {
            case "extensions": urlStr = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
            case "displays": urlStr = "x-apple.systempreferences:com.apple.Displays-Settings.extension"
            case "battery": urlStr = "x-apple.systempreferences:com.apple.Battery-Settings.extension"
            default: urlStr = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
            }
            if let u = URL(string: urlStr) { DispatchQueue.main.async { NSWorkspace.shared.open(u) } }
            return ["ok": true, "message": "Открыты Системные настройки"]

        default:
            return ["ok": false, "message": "Неизвестный метод: \(method)"]
        }
    }

    // MARK: - Remaining Action Implementations

    private func applyUiTweaks(params: [String: Any]) -> [String: Any] {
        var restartDock = false, restartFinder = false
        var actions: [String] = []

        if let fastDock = params["fastDock"] as? Bool {
            if fastDock {
                _ = runProcess("/usr/bin/defaults", ["write", "com.apple.dock", "autohide-time-modifier", "-float", "0.12"])
                _ = runProcess("/usr/bin/defaults", ["write", "com.apple.dock", "expose-animation-duration", "-float", "0.1"])
                _ = runProcess("/usr/bin/defaults", ["write", "com.apple.dock", "mineffect", "-string", "scale"])
                _ = runProcess("/usr/bin/defaults", ["write", "com.apple.dock", "launchanim", "-bool", "false"])
                actions.append("Dock: ускорен")
            } else {
                _ = runProcess("/usr/bin/defaults", ["delete", "com.apple.dock", "autohide-time-modifier"])
                _ = runProcess("/usr/bin/defaults", ["delete", "com.apple.dock", "expose-animation-duration"])
                _ = runProcess("/usr/bin/defaults", ["delete", "com.apple.dock", "mineffect"])
                _ = runProcess("/usr/bin/defaults", ["delete", "com.apple.dock", "launchanim"])
                actions.append("Dock: стандарт")
            }
            restartDock = true
        }

        if let fastWin = params["fastWindows"] as? Bool {
            if fastWin {
                _ = runProcess("/usr/bin/defaults", ["write", "-g", "NSAutomaticWindowAnimationsEnabled", "-bool", "false"])
                _ = runProcess("/usr/bin/defaults", ["write", "-g", "NSWindowResizeTime", "-float", "0.001"])
                _ = runProcess("/usr/bin/defaults", ["write", "com.apple.finder", "DisableAllAnimations", "-bool", "true"])
                actions.append("Окна/Finder: без задержек")
            } else {
                _ = runProcess("/usr/bin/defaults", ["delete", "-g", "NSAutomaticWindowAnimationsEnabled"])
                _ = runProcess("/usr/bin/defaults", ["delete", "-g", "NSWindowResizeTime"])
                _ = runProcess("/usr/bin/defaults", ["delete", "com.apple.finder", "DisableAllAnimations"])
                actions.append("Окна/Finder: стандарт")
            }
            restartFinder = true
        }

        if let fastKb = params["fastKeyboard"] as? Bool {
            if fastKb {
                _ = runProcess("/usr/bin/defaults", ["write", "-g", "KeyRepeat", "-int", "1"])
                _ = runProcess("/usr/bin/defaults", ["write", "-g", "InitialKeyRepeat", "-int", "12"])
                actions.append("Клавиатура: KeyRepeat=1")
            } else {
                _ = runProcess("/usr/bin/defaults", ["delete", "-g", "KeyRepeat"])
                _ = runProcess("/usr/bin/defaults", ["delete", "-g", "InitialKeyRepeat"])
                actions.append("Клавиатура: стандарт")
            }
        }

        if let crisp = params["crispFonts"] as? Bool {
            if crisp {
                _ = runProcess("/usr/bin/defaults", ["-currentHost", "write", "-g", "AppleFontSmoothing", "-int", "0"])
                actions.append("Шрифты: AppleFontSmoothing=0")
            } else {
                _ = runProcess("/usr/bin/defaults", ["-currentHost", "delete", "-g", "AppleFontSmoothing"])
                actions.append("Шрифты: стандарт")
            }
        }

        if restartDock { _ = runProcess("/usr/bin/killall", ["Dock"]) }
        if restartFinder { _ = runProcess("/usr/bin/killall", ["Finder"]) }

        let summary = actions.joined(separator: ", ")
        recordLog(action: "UI / Отклик macOS", command: "defaults write/delete + killall", ok: true, output: summary)
        return ["ok": true, "message": summary.isEmpty ? "Настройки обновлены" : summary, "data": getSnapshot(includeHeavy: false)]
    }

    private func quitUserProcess(pid: Int, force: Bool) -> [String: Any] {
        if pid == Int(getpid()) || pid <= 1 {
            return ["ok": false, "message": "Нельзя завершить системный или текущий процесс"]
        }
        let (_, uidOut, _) = runProcess("/bin/ps", ["-o", "uid=", "-p", String(pid)])
        guard let procUid = Int(uidOut.trimmingCharacters(in: .whitespacesAndNewlines)),
              procUid == Int(getuid()) else {
            return ["ok": false, "message": "Процесс PID \(pid) не принадлежит текущему пользователю"]
        }
        // Resume before terminate if it was frozen
        kill(pid_t(pid), SIGCONT)
        let rc = kill(pid_t(pid), force ? SIGKILL : SIGTERM)
        let ok = (rc == 0)
        stateLock.lock()
        manualFrozenPids.remove(Int32(pid))
        smartPausedPids.remove(Int32(pid))
        eCorePids.remove(Int32(pid))
        stateLock.unlock()
        let msg = ok ? "Процесс PID \(pid) завершён" : "Ошибка завершения PID \(pid)"
        recordLog(action: "Завершение процесса", command: "kill -\(force ? "9" : "15") \(pid)", ok: ok, output: msg)
        usleep(250_000)
        return ["ok": ok, "message": msg, "data": getSnapshot(includeHeavy: true)]
    }

    private func targetDirForScope(_ scope: String) -> URL {
        switch scope {
        case "system-agent": return URL(fileURLWithPath: "/Library/LaunchAgents")
        case "system-daemon": return URL(fileURLWithPath: "/Library/LaunchDaemons")
        default: return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        }
    }

    private func toggleLaunchAgent(params: [String: Any]) -> [String: Any] {
        guard let scope = params["scope"] as? String,
              let filename = params["filename"] as? String,
              let enable = params["enable"] as? Bool,
              !filename.contains("/"), !filename.contains(".."), filename.hasSuffix(".plist") else {
            return ["ok": false, "message": "Некорректные параметры агента"]
        }
        let liveURL = targetDirForScope(scope).appendingPathComponent(filename)
        let backupFileURL = disabledAgentsDir.appendingPathComponent("\(scope)__\(filename)")
        let uid = getuid()

        if scope == "user-agent" {
            let fm = FileManager.default
            if !enable {
                _ = runProcess("/bin/launchctl", ["bootout", "gui/\(uid)", liveURL.path])
                do {
                    if fm.fileExists(atPath: backupFileURL.path) { try fm.removeItem(at: backupFileURL) }
                    try fm.moveItem(at: liveURL, to: backupFileURL)
                    recordLog(action: "Отключить агент", command: "bootout + backup \(filename)", ok: true, output: "Отключено")
                    return ["ok": true, "message": "Агент \(filename) отключён и сохранён в бэкап", "data": getSnapshot(includeHeavy: true)]
                } catch { return ["ok": false, "message": error.localizedDescription] }
            } else {
                do {
                    if fm.fileExists(atPath: liveURL.path) { try fm.removeItem(at: liveURL) }
                    try fm.moveItem(at: backupFileURL, to: liveURL)
                    _ = runProcess("/bin/launchctl", ["bootstrap", "gui/\(uid)", liveURL.path])
                    recordLog(action: "Включить агент", command: "restore + bootstrap \(filename)", ok: true, output: "Включено")
                    return ["ok": true, "message": "Агент \(filename) возвращён в автозагрузку", "data": getSnapshot(includeHeavy: true)]
                } catch { return ["ok": false, "message": error.localizedDescription] }
            }
        } else {
            let domain = (scope == "system-daemon") ? "system" : "gui/\(uid)"
            let cmd = !enable
                ? "/bin/launchctl bootout \(domain) \(shellQuote(liveURL.path)) 2>/dev/null || true; /bin/mv \(shellQuote(liveURL.path)) \(shellQuote(backupFileURL.path))"
                : "/bin/mv \(shellQuote(backupFileURL.path)) \(shellQuote(liveURL.path)) && /usr/sbin/chown root:wheel \(shellQuote(liveURL.path)) && /bin/launchctl bootstrap \(domain) \(shellQuote(liveURL.path)) 2>/dev/null || true"
            let (ok, msg) = runPrivilegedShell(cmd, actionName: enable ? "Включить \(filename)" : "Отключить \(filename)")
            return ["ok": ok, "message": ok ? (enable ? "Восстановлено: \(filename)" : "Отключено: \(filename)") : msg, "data": getSnapshot(includeHeavy: true)]
        }
    }

    private func disableRecommendedAgents() -> [String: Any] {
        let startup = sampleStartupItems()
        guard let agents = startup["agents"] as? [[String: Any]] else {
            return ["ok": false, "message": "Не удалось прочитать список агентов"]
        }
        let targets = agents.filter { ($0["enabled"] as? Bool == true) && ($0["recommendedDisable"] as? Bool == true) }
        if targets.isEmpty {
            return ["ok": true, "message": "Все рекомендуемые фоновые агенты уже отключены", "data": getSnapshot(includeHeavy: true)]
        }
        let fm = FileManager.default
        let uid = getuid()
        var rootCmds: [String] = []
        var userDisabled = 0
        for a in targets {
            guard let scope = a["scope"] as? String, let fname = a["filename"] as? String else { continue }
            let live = targetDirForScope(scope).appendingPathComponent(fname)
            let bkp = disabledAgentsDir.appendingPathComponent("\(scope)__\(fname)")
            if scope == "user-agent" {
                _ = runProcess("/bin/launchctl", ["bootout", "gui/\(uid)", live.path])
                try? fm.removeItem(at: bkp)
                if (try? fm.moveItem(at: live, to: bkp)) != nil { userDisabled += 1 }
            } else {
                let dom = (scope == "system-daemon") ? "system" : "gui/\(uid)"
                rootCmds.append("/bin/launchctl bootout \(dom) \(shellQuote(live.path)) 2>/dev/null || true; /bin/mv \(shellQuote(live.path)) \(shellQuote(bkp.path))")
            }
        }
        if !rootCmds.isEmpty {
            let (ok, msg) = runPrivilegedShell(rootCmds.joined(separator: "; "), actionName: "Очистка системной автозагрузки (\(rootCmds.count))")
            if !ok {
                return ["ok": false, "message": "Пользовательских отключено: \(userDisabled). Системные не применены: \(msg)", "data": getSnapshot(includeHeavy: true)]
            }
        }
        recordLog(action: "Пакетная очистка автозагрузки", command: "user=\(userDisabled), system=\(rootCmds.count)", ok: true, output: "OK")
        return ["ok": true, "message": "Отключено фоновых агентов: \(userDisabled + rootCmds.count) (бэкап сохранён)", "data": getSnapshot(includeHeavy: true)]
    }

    private func toggleLegacyKext(params: [String: Any]) -> [String: Any] {
        guard let name = params["name"] as? String,
              let quarantine = params["quarantine"] as? Bool,
              !name.contains("/"), !name.contains(".."), name.hasSuffix(".kext") else {
            return ["ok": false, "message": "Некорректное имя kext"]
        }
        let live = URL(fileURLWithPath: "/Library/Extensions").appendingPathComponent(name)
        let bkp = disabledKextsDir.appendingPathComponent(name)
        let cmd = quarantine
            ? "/bin/mv \(shellQuote(live.path)) \(shellQuote(bkp.path))"
            : "/bin/mv \(shellQuote(bkp.path)) \(shellQuote(live.path)) && /usr/sbin/chown -R root:wheel \(shellQuote(live.path))"
        let (ok, msg) = runPrivilegedShell(cmd, actionName: quarantine ? "Карантин \(name)" : "Восстановить \(name)")
        return ["ok": ok, "message": ok ? (quarantine ? "\(name) убран в резерв" : "\(name) восстановлен") : msg, "data": getSnapshot(includeHeavy: true)]
    }

    private func applyKernelBatch(params: [String: Any]) -> [String: Any] {
        var cmds: [String] = []
        let totalRAMMB = Int(((Double(sysctlInt64("hw.memsize") ?? 8589934592)) / (1024.0 * 1024.0)).rounded())
        let maxSafeGPU = max(2048, totalRAMMB - 1536)

        if let wired = params["gpuWiredLimitMB"] as? Int {
            let clamped = (wired <= 0) ? 0 : min(maxSafeGPU, max(2048, wired))
            cmds.append("/usr/sbin/sysctl -w iogpu.wired_limit_mb=\(clamped)")
        }
        if let lowpri = params["lowpriThrottle"] as? Bool {
            cmds.append("/usr/sbin/sysctl -w debug.lowpri_throttle_enabled=\(lowpri ? 1 : 0)")
        }
        if let tcpBuf = params["tcpBufBytes"] as? Int {
            let clamped = min(16777216, max(2097152, tcpBuf))
            cmds.append("/usr/sbin/sysctl -w net.inet.tcp.autorcvbufmax=\(clamped) net.inet.tcp.autosndbufmax=\(clamped)")
        }
        if let dack = params["tcpDelayedAck"] as? Int {
            let clamped = min(3, max(0, dack))
            cmds.append("/usr/sbin/sysctl -w net.inet.tcp.delayed_ack=\(clamped)")
        }
        if let somax = params["somaxconn"] as? Int {
            let clamped = min(2048, max(128, somax))
            cmds.append("/usr/sbin/sysctl -w kern.ipc.somaxconn=\(clamped)")
        }
        if let powernap = params["powernap"] as? Bool {
            cmds.append("/usr/bin/pmset -a powernap \(powernap ? 1 : 0)")
        }
        if let tcpkeep = params["tcpkeepalive"] as? Bool {
            cmds.append("/usr/bin/pmset -a tcpkeepalive \(tcpkeep ? 1 : 0)")
        }
        if let hib = params["hibernatemode"] as? Int, (hib == 0 || hib == 3) {
            cmds.append("/usr/bin/pmset -a hibernatemode \(hib)")
        }
        if let awdlUp = params["awdlUp"] as? Bool {
            cmds.append("/sbin/ifconfig awdl0 \(awdlUp ? "up" : "down")")
        }

        if cmds.isEmpty {
            return ["ok": true, "message": "Нет изменений для применения", "data": getSnapshot(includeHeavy: false)]
        }

        let (ok, msg) = runPrivilegedShell(cmds.joined(separator: " && "), actionName: "Параметры ядра/сети/pmset")
        return ["ok": ok, "message": ok ? "Параметры ядра и питания применены (\(cmds.count))" : msg, "data": getSnapshot(includeHeavy: false)]
    }

    private func applyPreset(name: String) -> [String: Any] {
        switch name {
        case "streaming":
            let res = applyKernelBatch(params: ["awdlUp": false, "tcpBufBytes": 8388608, "tcpDelayedAck": 2, "somaxconn": 512])
            if (res["ok"] as? Bool) == true {
                _ = setSmartEcoApp(appName: "Dynamic Wallpaper", enabled: true)
                return ["ok": true, "message": "Профиль «Стриминг и игры» применён", "data": getSnapshot(includeHeavy: false)]
            }
            return res
        case "ssd_silent":
            let res = applyKernelBatch(params: ["powernap": false, "tcpkeepalive": false, "hibernatemode": 0, "lowpriThrottle": true])
            if (res["ok"] as? Bool) == true {
                _ = applyUiTweaks(params: ["fastDock": true, "fastWindows": true, "fastKeyboard": true, "crispFonts": true])
                _ = setDithering(enabled: false)
                _ = setSmartEcoApp(appName: "Dynamic Wallpaper", enabled: true)
                return ["ok": true, "message": "Профиль «Тишина, отклик и ресурс SSD» применён", "data": getSnapshot(includeHeavy: false)]
            }
            return res
        case "llm":
            let totalRAMMB = Int(((Double(sysctlInt64("hw.memsize") ?? 8589934592)) / (1024.0 * 1024.0)).rounded())
            let res = applyKernelBatch(params: ["gpuWiredLimitMB": max(4096, totalRAMMB - 1536), "lowpriThrottle": false])
            if (res["ok"] as? Bool) == true {
                return ["ok": true, "message": "Профиль «Локальные LLM» применён", "data": getSnapshot(includeHeavy: false)]
            }
            return res
        case "stock_kernel":
            return applyKernelBatch(params: [
                "awdlUp": true, "gpuWiredLimitMB": 0, "lowpriThrottle": true,
                "tcpBufBytes": 4194304, "tcpDelayedAck": 3, "somaxconn": 128,
                "powernap": true, "tcpkeepalive": true, "hibernatemode": 3
            ])
        default:
            return ["ok": false, "message": "Неизвестный профиль: \(name)"]
        }
    }

    private func revertPreset(name: String) -> [String: Any] {
        switch name {
        case "streaming":
            let res = applyKernelBatch(params: ["awdlUp": true, "tcpBufBytes": 4194304, "tcpDelayedAck": 3, "somaxconn": 128])
            if (res["ok"] as? Bool) == true {
                let pm = samplePmset()
                let ssdActive = (pm["powernap"] as? Bool) == false && (pm["hibernatemode"] as? Int) == 0
                if !ssdActive {
                    _ = setSmartEcoApp(appName: "Dynamic Wallpaper", enabled: false)
                }
                return ["ok": true, "message": "Профиль «Стриминг и игры» сброшен", "data": getSnapshot(includeHeavy: false)]
            }
            return res
        case "ssd_silent":
            let res = applyKernelBatch(params: ["powernap": true, "tcpkeepalive": true, "hibernatemode": 3])
            if (res["ok"] as? Bool) == true {
                _ = applyUiTweaks(params: ["fastDock": false, "fastWindows": false, "fastKeyboard": false, "crispFonts": false])
                _ = setDithering(enabled: true)
                let net = sampleNetwork()
                let streamingActive = (net["awdlUp"] as? Bool) == false
                if !streamingActive {
                    _ = setSmartEcoApp(appName: "Dynamic Wallpaper", enabled: false)
                }
                return ["ok": true, "message": "Профиль «Тишина, отклик и ресурс SSD» сброшен", "data": getSnapshot(includeHeavy: false)]
            }
            return res
        case "llm":
            let res = applyKernelBatch(params: ["gpuWiredLimitMB": 0, "lowpriThrottle": true])
            if (res["ok"] as? Bool) == true {
                return ["ok": true, "message": "Профиль «Локальные LLM» сброшен", "data": getSnapshot(includeHeavy: false)]
            }
            return res
        default:
            return ["ok": false, "message": "Неизвестный профиль: \(name)"]
        }
    }

    private func rollbackAll() -> [String: Any] {
        cleanupBeforeExit()
        stateLock.lock()
        smartEcoApps.removeAll()
        autoWatchdogEnabled = false
        keepDitherOff = false
        AudioGuard.shared.hfpGuardEnabled = false
        stateLock.unlock()
        saveConfig()

        _ = setMetalHud(enabled: false)
        _ = applyUiTweaks(params: ["fastDock": false, "fastWindows": false, "fastKeyboard": false, "crispFonts": false])

        if let data = try? Data(contentsOf: backupURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let disp = json["display"] as? [String: Any],
           let w = disp["width"] as? Int, let h = disp["height"] as? Int,
           let pw = disp["pixelWidth"] as? Int, let ph = disp["pixelHeight"] as? Int {
            _ = setDisplayMode(width: w, height: h, pixelWidth: pw, pixelHeight: ph)
            if let d = disp["ditherEnabled"] as? Bool { _ = setDithering(enabled: d) }
        }

        let fm = FileManager.default
        let uid = getuid()
        var rootRestore: [String] = [
            "/sbin/ifconfig awdl0 up",
            "/usr/sbin/sysctl -w iogpu.wired_limit_mb=0 debug.lowpri_throttle_enabled=1 net.inet.tcp.autorcvbufmax=4194304 net.inet.tcp.autosndbufmax=4194304 net.inet.tcp.delayed_ack=3 kern.ipc.somaxconn=128",
            "/usr/bin/pmset -a powernap 1 tcpkeepalive 1 hibernatemode 3 lowpowermode 0",
            "/usr/sbin/networksetup -setdnsservers Wi-Fi empty"
        ]
        if let disabled = try? fm.contentsOfDirectory(at: disabledAgentsDir, includingPropertiesForKeys: nil) {
            for f in disabled where f.pathExtension == "plist" {
                let parts = f.lastPathComponent.split(separator: "__", maxSplits: 1)
                let scope = parts.count == 2 ? String(parts[0]) : "user-agent"
                let origName = parts.count == 2 ? String(parts[1]) : f.lastPathComponent
                let dest = targetDirForScope(scope).appendingPathComponent(origName)
                if scope == "user-agent" {
                    try? fm.removeItem(at: dest)
                    if (try? fm.moveItem(at: f, to: dest)) != nil {
                        _ = runProcess("/bin/launchctl", ["bootstrap", "gui/\(uid)", dest.path])
                    }
                } else {
                    let dom = (scope == "system-daemon") ? "system" : "gui/\(uid)"
                    rootRestore.append("/bin/mv \(shellQuote(f.path)) \(shellQuote(dest.path)) && /usr/sbin/chown root:wheel \(shellQuote(dest.path)) && /bin/launchctl bootstrap \(dom) \(shellQuote(dest.path)) 2>/dev/null || true")
                }
            }
        }

        let (ok, msg) = runPrivilegedShell(rootRestore.joined(separator: "; "), actionName: "Полный откат настроек")
        return ["ok": ok, "message": ok ? "Все системные, Eco и UI-настройки возвращены к исходным" : "UI откачен; системные параметры: \(msg)", "data": getSnapshot(includeHeavy: true)]
    }
}
