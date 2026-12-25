import Cocoa
import CoreAudio

// MARK: - CoreAudio Bluetooth HFP Guard
// Keeps macOS default input pinned to the built-in MacBook Air microphone so Bluetooth
// headsets (Galaxy Buds, OnePlus Buds, AirPods) stay in crisp stereo A2DP instead of
// dropping to muffled 8-16 kHz HFP/SCO when an app requests microphone input.

final class AudioGuard {
    static let shared = AudioGuard()

    var hfpGuardEnabled: Bool = false {
        didSet {
            if hfpGuardEnabled {
                enforceBuiltInMicIfNeeded()
            }
        }
    }

    struct AudioDev {
        let id: AudioDeviceID
        let name: String
        let transport: UInt32
        let hasInput: Bool
        let hasOutput: Bool
        let isBluetooth: Bool
        let isBuiltIn: Bool
    }

    private init() {}

    private func getStringProp(_ devId: AudioDeviceID, selector: AudioObjectPropertySelector) -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(devId, &addr, 0, nil, &size, &cfStr)
        if status == noErr, let s = cfStr?.takeRetainedValue() {
            return s as String
        }
        return ""
    }

    private func getUInt32Prop(_ objId: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objId, &addr, 0, nil, &size, &val)
        return status == noErr ? val : 0
    }

    private func channelCount(_ devId: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(devId, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(devId, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let listPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    func listDevices() -> [AudioDev] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }

        return ids.map { id in
            let name = getStringProp(id, selector: kAudioObjectPropertyName)
            let transport = getUInt32Prop(id, selector: kAudioDevicePropertyTransportType)
            let inCh = channelCount(id, scope: kAudioDevicePropertyScopeInput)
            let outCh = channelCount(id, scope: kAudioDevicePropertyScopeOutput)
            let isBT = (transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)
            let isBuiltIn = (transport == kAudioDeviceTransportTypeBuiltIn)
            return AudioDev(id: id, name: name, transport: transport, hasInput: inCh > 0, hasOutput: outCh > 0, isBluetooth: isBT, isBuiltIn: isBuiltIn)
        }
    }

    func defaultInputDeviceID() -> AudioDeviceID {
        return AudioDeviceID(getUInt32Prop(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultInputDevice))
    }

    func defaultOutputDeviceID() -> AudioDeviceID {
        return AudioDeviceID(getUInt32Prop(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultOutputDevice))
    }

    @discardableResult
    func setDefaultInputDevice(_ devId: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = devId
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, size, &id) == noErr
    }

    func enforceBuiltInMicIfNeeded() {
        guard hfpGuardEnabled else { return }
        let devs = listDevices()
        let curIn = defaultInputDeviceID()
        guard let activeIn = devs.first(where: { $0.id == curIn }) else { return }
        if activeIn.isBluetooth {
            if let builtInMic = devs.first(where: { $0.hasInput && $0.isBuiltIn }) {
                _ = setDefaultInputDevice(builtInMic.id)
            }
        }
    }

    func getState() -> [String: Any] {
        let devs = listDevices()
        let curIn = defaultInputDeviceID()
        let curOut = defaultOutputDeviceID()
        let activeIn = devs.first(where: { $0.id == curIn })
        let activeOut = devs.first(where: { $0.id == curOut })
        let inputs: [[String: Any]] = devs.filter(\.hasInput).map { d in
            [
                "id": Int(d.id),
                "name": d.name,
                "isBluetooth": d.isBluetooth,
                "isBuiltIn": d.isBuiltIn,
                "isCurrent": d.id == curIn
            ]
        }
        return [
            "hfpGuardEnabled": hfpGuardEnabled,
            "currentInput": activeIn?.name ?? "-",
            "currentInputIsBluetooth": activeIn?.isBluetooth ?? false,
            "currentOutput": activeOut?.name ?? "-",
            "currentOutputIsBluetooth": activeOut?.isBluetooth ?? false,
            "inputs": inputs
        ]
    }
}

// MARK: - Native macOS Menu Bar Status Item (NSStatusItem)

final class MenuBarController: NSObject {
    private var statusItem: NSStatusItem?
    private weak var window: NSWindow?
    private var menu = NSMenu()
    private var statsItem = NSMenuItem(title: "Загрузка телеметрии…", action: nil, keyEquivalent: "")
    private var powerItem = NSMenuItem(title: "Питание: …", action: nil, keyEquivalent: "")
    private var focus8GBItem = NSMenuItem(title: "Игровой фокус (пауза браузеров)", action: #selector(toggleFocus8GB), keyEquivalent: "")
    private var watchdogItem = NSMenuItem(title: "Авто-режим игр и стриминга", action: #selector(toggleWatchdog), keyEquivalent: "")
    private var wallpaperEcoItem = NSMenuItem(title: "Eco-пауза живых обоев", action: #selector(toggleWallpaperEco), keyEquivalent: "")
    private var caffeinateItem = NSMenuItem(title: "Не засыпать (Caffeinate)", action: #selector(toggleCaffeinate), keyEquivalent: "")
    private var metalHudItem = NSMenuItem(title: "Metal Performance HUD", action: #selector(toggleMetalHud), keyEquivalent: "")
    private var updateItem = NSMenuItem(title: "Проверить обновления…", action: #selector(checkUpdatesFromMenu), keyEquivalent: "")

    var onStateChanged: (() -> Void)?
    var onOpenUpdatesTab: (() -> Void)?

    init(window: NSWindow) {
        self.window = window
        super.init()
        setupMenu()
    }

    private func setupMenu() {
        statsItem.isEnabled = false
        powerItem.isEnabled = false
        menu.addItem(statsItem)
        menu.addItem(powerItem)
        menu.addItem(.separator())

        for item in [focus8GBItem, watchdogItem, wallpaperEcoItem, caffeinateItem, metalHudItem] {
            item.target = self
            menu.addItem(item)
        }

        menu.addItem(.separator())
        updateItem.target = self
        menu.addItem(updateItem)

        let openItem = NSMenuItem(title: "Открыть окно MachTune", action: #selector(openWindow), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let quitItem = NSMenuItem(title: "Завершить MachTune (разморозить все)", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    func setVisible(_ visible: Bool) {
        DispatchQueue.main.async {
            if visible {
                if self.statusItem == nil {
                    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                    item.menu = self.menu
                    if let btn = item.button {
                        btn.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
                        btn.title = "Mac"
                    }
                    self.statusItem = item
                }
            } else {
                if let item = self.statusItem {
                    NSStatusBar.system.removeStatusItem(item)
                    self.statusItem = nil
                }
            }
        }
    }

    func updateDisplay(chipShort: String, cpuPct: Double, swapMB: Int, socTempC: Double, battWatts: Double, battPct: Int, focus8GB: Bool, watchdog: Bool, wpEco: Bool, caff: Bool, hud: Bool) {
        DispatchQueue.main.async {
            if let btn = self.statusItem?.button {
                let swapGB = String(format: "%.1fG", Double(swapMB) / 1024.0)
                let tag = chipShort.isEmpty ? "Mac" : chipShort
                if socTempC > 10 {
                    btn.title = String(format: "%@ %.0f%% · %.0f° · %@", tag, cpuPct, socTempC, swapGB)
                } else {
                    btn.title = String(format: "%@ %.0f%% · %@", tag, cpuPct, swapGB)
                }
            }
            let tempPart = socTempC > 10 ? String(format: " · SoC %.1f°C", socTempC) : ""
            self.statsItem.title = String(format: "CPU %.1f%%%@ · Swap %d МБ", cpuPct, tempPart, swapMB)
            let wStr = String(format: "%.1f Вт", abs(battWatts))
            self.powerItem.title = "Батарея \(battPct)% · \(battWatts >= 0 ? "заряд/сеть" : "расход") \(wStr)"
            self.focus8GBItem.state = focus8GB ? .on : .off
            self.watchdogItem.state = watchdog ? .on : .off
            self.wallpaperEcoItem.state = wpEco ? .on : .off
            self.caffeinateItem.state = caff ? .on : .off
            self.metalHudItem.state = hud ? .on : .off
            let (hasUpd, ver) = AppUpdater.shared.hasAvailableUpdate()
            self.updateItem.title = hasUpd ? "Обновление доступно (v\(ver))…" : "Проверить обновления…"
        }
    }

    @objc private func checkUpdatesFromMenu() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        onOpenUpdatesTab?()
        DispatchQueue.global(qos: .userInitiated).async {
            _ = AppUpdater.shared.checkForUpdates(manual: true)
            self.onStateChanged?()
        }
    }

    @objc private func toggleFocus8GB() {
        let cur = SystemEngine.shared.isFocus8GBActive()
        _ = SystemEngine.shared.toggleFocus8GB(active: !cur, runPurgeAfter: false)
        onStateChanged?()
    }

    @objc private func toggleWatchdog() {
        let cur = SystemEngine.shared.autoWatchdogEnabled
        _ = SystemEngine.shared.setAutomationSettings(params: ["autoWatchdog": !cur])
        onStateChanged?()
    }

    @objc private func toggleWallpaperEco() {
        let isOn = SystemEngine.shared.isAppInSmartEco("Dynamic Wallpaper")
        _ = SystemEngine.shared.setSmartEcoApp(appName: "Dynamic Wallpaper", enabled: !isOn)
        onStateChanged?()
    }

    @objc private func toggleCaffeinate() {
        let cur = SystemEngine.shared.isCaffeinateRunning()
        _ = SystemEngine.shared.setCaffeinate(enabled: !cur, minutes: 0)
        onStateChanged?()
    }

    @objc private func toggleMetalHud() {
        let cur = SystemEngine.shared.getMetalHudEnabled()
        _ = SystemEngine.shared.setMetalHud(enabled: !cur)
        onStateChanged?()
    }

    @objc private func openWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    @objc private func quitApp() {
        SystemEngine.shared.cleanupBeforeExit()
        NSApp.terminate(nil)
    }
}
