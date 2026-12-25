import Cocoa
import WebKit

// MARK: - Local Offline Bundle Scheme Handler (machtune://app/...)

final class AppSchemeHandler: NSObject, WKURLSchemeHandler {
    private let webRoot: URL

    init(webRoot: URL) {
        self.webRoot = webRoot
        super.init()
    }

    private func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "woff2": return "font/woff2"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "glsl": return "text/plain; charset=utf-8"
        default: return "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(NSError(domain: "MachTune", code: 400))
            return
        }
        var relPath = url.path
        if relPath.isEmpty || relPath == "/" { relPath = "/index.html" }
        if relPath.hasPrefix("/") { relPath.removeFirst() }

        let candidate = webRoot.appendingPathComponent(relPath).standardizedFileURL
        guard candidate.path.hasPrefix(webRoot.standardizedFileURL.path),
              let data = try? Data(contentsOf: candidate) else {
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didReceive(Data("Not found".utf8))
            urlSchemeTask.didFinish()
            return
        }

        let headers = [
            "Content-Type": mimeType(for: candidate.pathExtension),
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-cache"
        ]
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

// MARK: - AppDelegate & Native Window + MenuBar Shell

final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, NSWindowDelegate {
    private var window: NSWindow!
    private var webView: WKWebView!
    private var menuBar: MenuBarController!
    private var automationTimer: DispatchSourceTimer?
    private let rpcQueue = DispatchQueue(label: "local.machtune.rpc", qos: .userInitiated)
    private let autoQueue = DispatchQueue(label: "local.machtune.auto", qos: .utility)

    private func resolveWebRoot() -> URL {
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent("web"),
           FileManager.default.fileExists(atPath: resURL.appendingPathComponent("index.html").path) {
            return resURL
        }
        let cwdWeb = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("web")
        if FileManager.default.fileExists(atPath: cwdWeb.appendingPathComponent("index.html").path) {
            return cwdWeb
        }
        return Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("web")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(AppSchemeHandler(webRoot: resolveWebRoot()), forURLScheme: "machtune")
        cfg.userContentController.add(self, name: "machTune")
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")

        let rect = NSRect(x: 0, y: 0, width: 1200, height: 800)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "MachTune"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 820, height: 580)
        window.delegate = self
        window.center()

        webView = WKWebView(frame: rect, configuration: cfg)
        webView.autoresizingMask = [.width, .height]
        webView.setValue(false, forKey: "drawsBackground")

        window.contentView = webView
        let launchedInBackground = CommandLine.arguments.contains("--background")
        if !launchedInBackground {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        // Setup Native MenuBar Status Item
        menuBar = MenuBarController(window: window)
        menuBar.setVisible(SystemEngine.shared.menuBarEnabled || launchedInBackground)
        menuBar.onStateChanged = { [weak self] in
            self?.notifyWebRefresh()
        }
        menuBar.onOpenUpdatesTab = { [weak self] in
            DispatchQueue.main.async {
                self?.webView.evaluateJavaScript("window.location.hash = '#log';", completionHandler: nil)
            }
        }

        SystemEngine.shared.onMenuBarUpdate = { [weak self] visible, chipShort, cpu, swapMB, socTemp, battW, battPct, focus8GB, wd, wpEco, caff, hud in
            self?.menuBar.setVisible(visible)
            self?.menuBar.updateDisplay(chipShort: chipShort, cpuPct: cpu, swapMB: swapMB, socTempC: socTemp, battWatts: battW, battPct: battPct, focus8GB: focus8GB, watchdog: wd, wpEco: wpEco, caff: caff, hud: hud)
        }

        // Background 2.5s Smart Eco + Auto-Watchdog + HFP Guard + MenuBar loop
        let timer = DispatchSource.makeTimerSource(queue: autoQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 2.5)
        timer.setEventHandler {
            SystemEngine.shared.runAutomationTick()
        }
        timer.resume()
        automationTimer = timer

        if let startURL = URL(string: "machtune://app/index.html") {
            webView.load(URLRequest(url: startURL))
        }

        // Silent background check for GitHub Releases updates 4s after launch
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 4.0) { [weak self] in
            let (ok, _) = AppUpdater.shared.checkForUpdates(manual: false)
            if ok {
                self?.notifyWebRefresh()
            }
        }
    }

    // Keep running in menu bar when window is closed if MenuBar icon is active
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return !SystemEngine.shared.menuBarEnabled
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window.makeKeyAndOrderFront(nil) }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        automationTimer?.cancel()
        SystemEngine.shared.cleanupBeforeExit()
    }

    private func notifyWebRefresh() {
        DispatchQueue.main.async {
            self.webView.evaluateJavaScript("window.__machTuneRefresh && window.__machTuneRefresh();", completionHandler: nil)
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "О программе MachTune", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Скрыть MachTune", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Завершить MachTune", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Правка")
        editMenu.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Повторить", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Выбрать все", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        let viewItem = NSMenuItem()
        mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: "Вид")
        viewMenu.addItem(withTitle: "Обновить интерфейс", action: #selector(reloadWebView), keyEquivalent: "r")
        viewItem.submenu = viewMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func reloadWebView() {
        webView.reload()
    }

    // MARK: - WKScriptMessageHandler Bridge

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "machTune",
              let payload = message.body as? [String: Any],
              let id = payload["id"] as? String,
              let method = payload["method"] as? String else {
            return
        }
        let params = (payload["params"] as? [String: Any]) ?? [:]

        if method == "setAppearance" {
            let mode = params["mode"] as? String ?? "system"
            DispatchQueue.main.async {
                switch mode {
                case "dark": self.window.appearance = NSAppearance(named: .darkAqua)
                case "light": self.window.appearance = NSAppearance(named: .aqua)
                default: self.window.appearance = nil
                }
            }
            sendReply(id: id, result: ["ok": true])
            return
        }

        rpcQueue.async {
            let result = SystemEngine.shared.handleRPC(method: method, params: params)
            self.sendReply(id: id, result: result)
        }
    }

    private func sendReply(id: String, result: [String: Any]) {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: ["id": id, "result": result]),
              let jsonStr = String(data: jsonData, encoding: .utf8) else {
            return
        }
        DispatchQueue.main.async {
            let js = "window.__machTuneResolve && window.__machTuneResolve(\(jsonStr));"
            self.webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
