import Foundation
import IOKit
import CoreWLAN
import Darwin

// MARK: - Native Apple Silicon Thermal Sensors (IOHIDEventSystemClient, No Root)

final class ThermalSensors {
    static let shared = ThermalSensors()

    private typealias CreateFunc = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias SetMatchingFunc = @convention(c) (UnsafeMutableRawPointer, CFDictionary?) -> Void
    private typealias CopyServicesFunc = @convention(c) (UnsafeMutableRawPointer) -> CFArray?
    private typealias CopyPropertyFunc = @convention(c) (UnsafeMutableRawPointer, CFString) -> CFTypeRef?
    private typealias CopyEventFunc = @convention(c) (UnsafeMutableRawPointer, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
    private typealias GetFloatValueFunc = @convention(c) (UnsafeMutableRawPointer, UInt32) -> Double

    private var handle: UnsafeMutableRawPointer?
    private var fnCreate: CreateFunc?
    private var fnSetMatching: SetMatchingFunc?
    private var fnCopyServices: CopyServicesFunc?
    private var fnCopyProperty: CopyPropertyFunc?
    private var fnCopyEvent: CopyEventFunc?
    private var fnGetFloat: GetFloatValueFunc?
    private var hidClient: UnsafeMutableRawPointer?
    private let lock = NSLock()

    private init() {
        guard let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else { return }
        handle = h
        if let s = dlsym(h, "IOHIDEventSystemClientCreate") { fnCreate = unsafeBitCast(s, to: CreateFunc.self) }
        if let s = dlsym(h, "IOHIDEventSystemClientSetMatching") { fnSetMatching = unsafeBitCast(s, to: SetMatchingFunc.self) }
        if let s = dlsym(h, "IOHIDEventSystemClientCopyServices") { fnCopyServices = unsafeBitCast(s, to: CopyServicesFunc.self) }
        if let s = dlsym(h, "IOHIDServiceClientCopyProperty") { fnCopyProperty = unsafeBitCast(s, to: CopyPropertyFunc.self) }
        if let s = dlsym(h, "IOHIDServiceClientCopyEvent") { fnCopyEvent = unsafeBitCast(s, to: CopyEventFunc.self) }
        if let s = dlsym(h, "IOHIDEventGetFloatValue") { fnGetFloat = unsafeBitCast(s, to: GetFloatValueFunc.self) }

        if let create = fnCreate, let setMatch = fnSetMatching, let client = create(kCFAllocatorDefault) {
            let filter: [String: Any] = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5]
            setMatch(client, filter as CFDictionary)
            hidClient = client
        }
    }

    func sample() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }

        var socTemps: [Double] = []
        var nandTemps: [Double] = []
        var battTemps: [Double] = []
        var caseTemps: [Double] = []
        var allSensors: [[String: Any]] = []
        var seenNames = Set<String>()

        if let client = hidClient,
           let copyServices = fnCopyServices,
           let copyProp = fnCopyProperty,
           let copyEvent = fnCopyEvent,
           let getFloat = fnGetFloat,
           let cfArr = copyServices(client) as? [AnyObject] {

            for obj in cfArr {
                let ptr = Unmanaged.passUnretained(obj).toOpaque()
                let rawName = (copyProp(ptr, "Product" as CFString) as? String) ?? ""
                guard !rawName.isEmpty else { continue }
                guard let ev = copyEvent(ptr, 15, 0, 0) else { continue }
                let val = getFloat(ev, 15 << 16)
                Unmanaged<AnyObject>.fromOpaque(ev).release()

                guard val.isFinite, val > 10.0, val < 125.0 else { continue }
                let rounded = (val * 10.0).rounded() / 10.0
                let low = rawName.lowercased()

                if low.contains("tdie") || low.contains("soc") || low.contains("mtr") {
                    socTemps.append(rounded)
                } else if low.contains("nand") || low.contains("ssd") {
                    nandTemps.append(rounded)
                } else if low.contains("battery") || low.contains("gas gauge") {
                    battTemps.append(rounded)
                } else if low.contains("tdev") || low.contains("palm") || low.contains("airflow") {
                    caseTemps.append(rounded)
                }

                if !seenNames.contains(rawName) {
                    seenNames.insert(rawName)
                    let group: String
                    if low.contains("tdie") || low.contains("soc") { group = "SoC M2" }
                    else if low.contains("nand") || low.contains("ssd") { group = "SSD NAND" }
                    else if low.contains("battery") || low.contains("gas gauge") { group = "Батарея" }
                    else { group = "Плата" }
                    allSensors.append(["name": rawName, "group": group, "tempC": rounded])
                }
            }
        }

        let socMax = socTemps.max() ?? 0.0
        let socAvg = socTemps.isEmpty ? 0.0 : ((socTemps.reduce(0, +) / Double(socTemps.count)) * 10.0).rounded() / 10.0
        let nandMax = nandTemps.max() ?? 0.0
        let battAvg = battTemps.isEmpty ? 0.0 : ((battTemps.reduce(0, +) / Double(battTemps.count)) * 10.0).rounded() / 10.0
        let caseAvg = caseTemps.isEmpty ? 0.0 : ((caseTemps.reduce(0, +) / Double(caseTemps.count)) * 10.0).rounded() / 10.0

        let tState = ProcessInfo.processInfo.thermalState
        let stateKey: String
        let stateLabel: String
        switch tState {
        case .nominal:
            stateKey = "nominal"; stateLabel = "Норма"
        case .fair:
            stateKey = "fair"; stateLabel = "Тёплый"
        case .serious:
            stateKey = "serious"; stateLabel = "Нагрев"
        case .critical:
            stateKey = "critical"; stateLabel = "Троттлинг"
        @unknown default:
            stateKey = "nominal"; stateLabel = "Норма"
        }

        allSensors.sort { ($0["tempC"] as? Double ?? 0) > ($1["tempC"] as? Double ?? 0) }

        return [
            "socMaxC": socMax,
            "socAvgC": socAvg,
            "nandC": nandMax,
            "batteryC": battAvg,
            "caseC": caseAvg,
            "sensorCount": allSensors.count,
            "thermalState": stateKey,
            "thermalLabel": stateLabel,
            "sensors": Array(allSensors.prefix(12))
        ]
    }
}

// MARK: - Rolling 5-Minute Telemetry History (for Sparklines)

final class TelemetryHistory {
    static let shared = TelemetryHistory()
    private let lock = NSLock()
    private let maxPoints = 96

    private var cpu: [Double] = []
    private var gpu: [Double] = []
    private var swapMB: [Int] = []
    private var socTempC: [Double] = []
    private var battWatts: [Double] = []

    func push(cpuVal: Double, gpuVal: Double, swapVal: Int, socVal: Double, wattsVal: Double) {
        lock.lock()
        defer { lock.unlock() }
        append(&cpu, (cpuVal * 10).rounded() / 10)
        append(&gpu, (gpuVal * 10).rounded() / 10)
        appendInt(&swapMB, swapVal)
        append(&socTempC, (socVal * 10).rounded() / 10)
        append(&battWatts, (abs(wattsVal) * 10).rounded() / 10)
    }

    func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "cpu": cpu,
            "gpu": gpu,
            "swapMB": swapMB,
            "socTempC": socTempC,
            "battWatts": battWatts
        ]
    }

    private func append(_ arr: inout [Double], _ val: Double) {
        arr.append(val)
        if arr.count > maxPoints { arr.removeFirst(arr.count - maxPoints) }
    }

    private func appendInt(_ arr: inout [Int], _ val: Int) {
        arr.append(val)
        if arr.count > maxPoints { arr.removeFirst(arr.count - maxPoints) }
    }
}

// MARK: - CoreWLAN Wi-Fi Radio Diagnostics + NVMe S.M.A.R.T.

enum HardwareProbes {
    static func sampleWifiRadio() -> [String: Any] {
        guard let iface = CWWiFiClient.shared().interface() else {
            return ["connected": false]
        }
        let rssi = iface.rssiValue()
        let noise = iface.noiseMeasurement()
        let tx = iface.transmitRate()
        let connected = (rssi != 0 || tx > 0)
        let snr = connected ? (rssi - noise) : 0
        let ch = iface.wlanChannel()
        let chNum = ch?.channelNumber ?? 0

        let bandStr: String
        switch ch?.channelBand {
        case .band2GHz: bandStr = "2,4 ГГц"
        case .band5GHz: bandStr = "5 ГГц"
        case .band6GHz: bandStr = "6 ГГц"
        default: bandStr = "-"
        }

        let widthMHz: Int
        switch ch?.channelWidth {
        case .width20MHz: widthMHz = 20
        case .width40MHz: widthMHz = 40
        case .width80MHz: widthMHz = 80
        case .width160MHz: widthMHz = 160
        default: widthMHz = 0
        }

        let phyStr: String
        switch iface.activePHYMode() {
        case .mode11ax: phyStr = "Wi-Fi 6 (802.11ax)"
        case .mode11ac: phyStr = "Wi-Fi 5 (802.11ac)"
        case .mode11n: phyStr = "Wi-Fi 4 (802.11n)"
        case .mode11a: phyStr = "802.11a"
        case .mode11g: phyStr = "802.11g"
        case .mode11b: phyStr = "802.11b"
        default: phyStr = "Нет сигнала"
        }

        let quality: String
        if !connected { quality = "Нет Wi-Fi" }
        else if snr >= 30 && widthMHz >= 80 && bandStr != "2,4 ГГц" { quality = "Отлично для стриминга" }
        else if snr >= 22 { quality = "Хороший сигнал" }
        else { quality = "Слабый сигнал / помехи" }

        return [
            "connected": connected,
            "interface": iface.interfaceName ?? "en0",
            "rssi": rssi,
            "noise": noise,
            "snr": snr,
            "txRateMbps": Int(tx.rounded()),
            "channel": chNum,
            "band": bandStr,
            "widthMHz": widthMHz,
            "phyMode": phyStr,
            "quality": quality
        ]
    }

    static func sampleNvmeSmart() -> [String: Any] {
        let s = mach_read_nvme_smart()
        return [
            "valid": s.valid,
            "criticalWarning": Int(s.criticalWarning),
            "availableSparePct": Int(s.availableSpare),
            "availableSpareThresholdPct": Int(s.availableSpareThreshold),
            "percentageUsed": Int(s.percentageUsed),
            "healthRemainingPct": max(0, 100 - Int(s.percentageUsed)),
            "temperatureC": (s.temperatureC * 10.0).rounded() / 10.0,
            "tbRead": (s.tbRead * 100.0).rounded() / 100.0,
            "tbWritten": (s.tbWritten * 100.0).rounded() / 100.0,
            "powerCycles": Int(s.powerCycles),
            "powerOnHours": Int(s.powerOnHours),
            "unsafeShutdowns": Int(s.unsafeShutdowns),
            "mediaErrors": Int(s.mediaErrors)
        ]
    }
}
