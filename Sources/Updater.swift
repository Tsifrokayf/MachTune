import Cocoa
import Foundation

// MARK: - Native GitHub Releases Self-Updater (Zero External Frameworks)

final class AppUpdater {
    static let shared = AppUpdater()

    private let repo = "Tsifrokayf/MachTune"
    private let latestAPIURL = URL(string: "https://api.github.com/repos/Tsifrokayf/MachTune/releases/latest")!
    private let lock = NSLock()

    private var status: String = "idle"       // idle | checking | up_to_date | available | installing | error
    private var latestVersion: String = ""
    private var releaseName: String = ""
    private var releaseNotes: String = ""
    private var htmlUrl: String = "https://github.com/Tsifrokayf/MachTune/releases"
    private var downloadUrl: String = ""
    private var assetName: String = ""
    private var assetSizeKB: Int = 0
    private var checkedAt: String = ""
    private var lastError: String = ""

    private init() {}

    var currentVersion: String {
        return (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "3.1.0"
    }

    static func parseSemver(_ raw: String) -> [Int] {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
            .components(separatedBy: "-").first ?? ""
        return cleaned.split(separator: ".").map { Int($0) ?? 0 }
    }

    static func isNewer(remote: String, local: String) -> Bool {
        let r = parseSemver(remote)
        let l = parseSemver(local)
        let count = max(r.count, l.count)
        guard count > 0 else { return false }
        for i in 0..<count {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }

    func getState() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "status": status,
            "currentVersion": currentVersion,
            "latestVersion": latestVersion,
            "hasUpdate": status == "available",
            "releaseName": releaseName,
            "notes": releaseNotes,
            "htmlUrl": htmlUrl,
            "downloadUrl": downloadUrl,
            "assetName": assetName,
            "assetSizeKB": assetSizeKB,
            "checkedAt": checkedAt,
            "error": lastError
        ]
    }

    func hasAvailableUpdate() -> (Bool, String) {
        lock.lock()
        defer { lock.unlock() }
        return (status == "available", latestVersion)
    }

    @discardableResult
    func checkForUpdates(manual: Bool) -> (Bool, String) {
        lock.lock()
        if status == "installing" {
            lock.unlock()
            return (false, "Обновление уже устанавливается")
        }
        status = "checking"
        lastError = ""
        lock.unlock()

        var req = URLRequest(url: latestAPIURL)
        req.timeoutInterval = 12.0
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("MachTune/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let sem = DispatchSemaphore(value: 0)
        var respData: Data?
        var respHTTP: HTTPURLResponse?
        var respErr: Error?

        let task = URLSession.shared.dataTask(with: req) { data, response, error in
            respData = data
            respHTTP = response as? HTTPURLResponse
            respErr = error
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 14.0)

        let nowIso = ISO8601DateFormatter().string(from: Date())

        if let err = respErr {
            lock.lock()
            status = "error"
            checkedAt = nowIso
            lastError = "Не удалось связаться с GitHub: \(err.localizedDescription)"
            lock.unlock()
            return (false, lastError)
        }

        guard let http = respHTTP, http.statusCode == 200,
              let data = respData,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else {
            let code = respHTTP?.statusCode ?? 0
            lock.lock()
            status = "error"
            checkedAt = nowIso
            lastError = code == 403 ? "Лимит запросов GitHub API, попробуйте позже" : "Ответ GitHub API: HTTP \(code)"
            lock.unlock()
            return (false, lastError)
        }

        let cleanRemote = tag.replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
        let rName = (json["name"] as? String) ?? "MachTune \(tag)"
        let rNotes = (json["body"] as? String) ?? ""
        let rHtml = (json["html_url"] as? String) ?? "https://github.com/\(repo)/releases"

        var dlUrl = ""
        var dlName = ""
        var dlSizeKB = 0
        if let assets = json["assets"] as? [[String: Any]] {
            if let zip = assets.first(where: { a in
                let n = (a["name"] as? String ?? "").lowercased()
                return n.hasSuffix(".zip") && n.contains("machtune")
            }) ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased().hasSuffix(".zip") }) {
                dlUrl = (zip["browser_download_url"] as? String) ?? ""
                dlName = (zip["name"] as? String) ?? ""
                dlSizeKB = Int(((zip["size"] as? Double) ?? 0) / 1024.0)
            }
        }

        let newer = AppUpdater.isNewer(remote: cleanRemote, local: currentVersion)

        lock.lock()
        latestVersion = cleanRemote
        releaseName = rName
        releaseNotes = rNotes
        htmlUrl = rHtml
        downloadUrl = dlUrl
        assetName = dlName
        assetSizeKB = dlSizeKB
        checkedAt = nowIso
        lastError = ""
        status = newer ? "available" : "up_to_date"
        lock.unlock()

        let msg = newer
            ? "Доступна новая версия MachTune v\(cleanRemote)"
            : "У вас установлена последняя версия (v\(currentVersion))"
        return (true, msg)
    }

    func installAvailableUpdate() -> (Bool, String) {
        lock.lock()
        let urlStr = downloadUrl
        let ver = latestVersion
        let curStatus = status
        if curStatus == "installing" {
            lock.unlock()
            return (false, "Установка уже запущена")
        }
        guard !urlStr.isEmpty else {
            lock.unlock()
            return (false, "Ссылка на архив релиза не найдена. Нажмите «Проверить обновления».")
        }
        // Strict origin allowlist: only official Tsifrokayf/MachTune release downloads
        guard urlStr.hasPrefix("https://github.com/Tsifrokayf/MachTune/releases/download/"),
              let dlURL = URL(string: urlStr) else {
            lock.unlock()
            return (false, "Недоверенный адрес загрузки обновления")
        }
        status = "installing"
        lastError = ""
        lock.unlock()

        let targetApp = Bundle.main.bundleURL
        guard targetApp.pathExtension == "app" else {
            lock.lock()
            status = "available"
            lastError = "Автообновление доступно только из собранного MachTune.app"
            lock.unlock()
            return (false, lastError)
        }

        let fm = FileManager.default
        let workDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MachTune-update-\(UUID().uuidString)", isDirectory: true)
        let zipURL = workDir.appendingPathComponent("MachTune-update.zip")
        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)

        func fail(_ message: String) -> (Bool, String) {
            try? fm.removeItem(at: workDir)
            lock.lock()
            status = "error"
            lastError = message
            lock.unlock()
            return (false, message)
        }

        do {
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        } catch {
            return fail("Не удалось создать временную папку: \(error.localizedDescription)")
        }

        // Download release zip natively via URLSession
        var req = URLRequest(url: dlURL)
        req.timeoutInterval = 90.0
        req.setValue("MachTune/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let sem = DispatchSemaphore(value: 0)
        var tempFile: URL?
        var httpCode = 0
        var dlErr: Error?

        let task = URLSession.shared.downloadTask(with: req) { localURL, response, error in
            httpCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            dlErr = error
            if let local = localURL {
                try? fm.moveItem(at: local, to: zipURL)
                tempFile = zipURL
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 95.0)

        if let err = dlErr {
            return fail("Ошибка загрузки архива: \(err.localizedDescription)")
        }
        guard httpCode == 200, tempFile != nil, fm.fileExists(atPath: zipURL.path) else {
            return fail("Не удалось скачать релиз (HTTP \(httpCode))")
        }

        // Extract with macOS ditto (preserves permissions & code signature)
        let dittoProc = Process()
        dittoProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        dittoProc.arguments = ["-xk", zipURL.path, extractDir.path]
        do {
            try dittoProc.run()
            dittoProc.waitUntilExit()
        } catch {
            return fail("Не удалось распаковать архив: \(error.localizedDescription)")
        }
        guard dittoProc.terminationStatus == 0 else {
            return fail("Ошибка распаковки архива (ditto код \(dittoProc.terminationStatus))")
        }

        // Locate MachTune.app inside extracted directory
        var newAppURL = extractDir.appendingPathComponent("MachTune.app")
        if !fm.fileExists(atPath: newAppURL.path),
           let items = try? fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil),
           let found = items.first(where: { $0.pathExtension == "app" }) {
            newAppURL = found
        }

        let newBinURL = newAppURL.appendingPathComponent("Contents/MacOS/MachTune")
        guard fm.fileExists(atPath: newBinURL.path), fm.isExecutableFile(atPath: newBinURL.path) else {
            return fail("В скачанном архиве не найден исполняемый файл MachTune.app")
        }

        // Verify valid 64-bit Mach-O magic header (0xfeedfacf or 0xcffaedfe)
        if let fh = try? FileHandle(forReadingFrom: newBinURL) {
            let magic = fh.readData(ofLength: 4)
            try? fh.close()
            let validMagic = magic.count == 4 && (
                (magic[0] == 0xcf && magic[1] == 0xfa && magic[2] == 0xed && magic[3] == 0xfe) ||
                (magic[0] == 0xfe && magic[1] == 0xed && magic[2] == 0xfa && magic[3] == 0xcf)
            )
            if !validMagic {
                return fail("Проверка бинарного файла не пройдена")
            }
        }

        // Strip quarantine xattr from newly extracted bundle
        let xattrProc = Process()
        xattrProc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattrProc.arguments = ["-dr", "com.apple.quarantine", newAppURL.path]
        try? xattrProc.run()
        xattrProc.waitUntilExit()

        let parentDir = targetApp.deletingLastPathComponent()
        let pid = getpid()

        func shQuote(_ s: String) -> String {
            return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        let backupApp = targetApp.path + ".old"
        let swapScript = """
        PID=\(pid)
        TARGET=\(shQuote(targetApp.path))
        NEWAPP=\(shQuote(newAppURL.path))
        BACKUP=\(shQuote(backupApp))
        WORKDIR=\(shQuote(workDir.path))
        i=0
        while kill -0 "$PID" 2>/dev/null && [ $i -lt 50 ]; do
          /bin/sleep 0.2
          i=$((i + 1))
        done
        /bin/rm -rf "$BACKUP"
        if /bin/mv "$TARGET" "$BACKUP"; then
          if /bin/mv "$NEWAPP" "$TARGET"; then
            /bin/rm -rf "$BACKUP" "$WORKDIR"
            /usr/bin/open "$TARGET"
          else
            /bin/mv "$BACKUP" "$TARGET"
            /bin/rm -rf "$WORKDIR"
            /usr/bin/open "$TARGET"
          fi
        else
          /bin/rm -rf "$WORKDIR"
        fi
        """

        if fm.isWritableFile(atPath: parentDir.path) && fm.isWritableFile(atPath: targetApp.path) {
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = ["-c", swapScript]
            helper.standardOutput = FileHandle.nullDevice
            helper.standardError = FileHandle.nullDevice
            do {
                try helper.run()
            } catch {
                return fail("Не удалось запустить установщик: \(error.localizedDescription)")
            }
        } else {
            // Target directory (e.g., locked /Applications) requires administrator privileges
            let escaped = swapScript
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let osa = Process()
            osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            osa.arguments = ["-e", "do shell script \"\(escaped) >/dev/null 2>&1 &\" with administrator privileges"]
            do {
                try osa.run()
                osa.waitUntilExit()
                if osa.terminationStatus != 0 {
                    return fail("Установка отменена пользователем")
                }
            } catch {
                return fail("Ошибка запуска с правами администратора: \(error.localizedDescription)")
            }
        }

        // Safely unfreeze all SIGSTOP processes and terminate so helper swaps and relaunches MachTune
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            SystemEngine.shared.cleanupBeforeExit()
            NSApp.terminate(nil)
        }

        return (true, "Обновление v\(ver) скачано. Перезапуск MachTune…")
    }
}
