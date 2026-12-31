import AppKit
import BB1Core
import WebKit

/// The dashboard's contents as the shared React UI (apps/ui), the page the Linux app shows, in a web view.
///
/// - The page (apps/ui/dist/index.html, copied to bb1.app/Contents/Resources/ui/ by scripts/bundle.sh) is
///   served as bb1://localhost/, and your other Macs' screenshots as bb1://localhost/preview/<name>.
///   `BB1_UI_URL=http://localhost:5173` loads the UI's dev server instead (cd apps/ui && bun run dev).
/// - App → page: the whole state (apps/ui/src/types.ts, State) through window.bb1Receive, whenever
///   something changes and once a second while the window is open.
/// - Page → app: one JSON command per message (window.webkit.messageHandlers.bb1).
///
/// Every command runs the same code the native pages run. `stream` is the one that's connecting: the page shows
/// that (and asks for the pairing code); with the first picture it moves to its own window and is null again
/// here. The window has no title bar: the page reaches its top and moves it (`frame`, `dragWindow`). If the page isn't there, doesn't load, doesn't
/// start or keeps crashing, the Dashboard falls back to its native pages.
final class WebDashboard: NSObject, WKNavigationDelegate {
    /// The page's background (--bg in apps/ui/src/styles.css), so nothing flashes white.
    static let background = NSColor(srgbRed: 9 / 255, green: 9 / 255, blue: 10 / 255, alpha: 1)
    private static var logDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/bb1", isDirectory: true)
    }

    private weak var dashboard: Dashboard?
    private let webView: DashboardWebView
    private let server: PageServer
    private let startURL: URL
    /// The page said "ready": it has its bb1Receive and wants the state.
    private var ready = false
    var isReady: Bool { ready }
    /// The last state sent, so an unchanged one isn't sent again every second.
    private var lastState: String?
    private var pushQueued = false
    /// A page asked for (Settings from the menu bar) before the page was ready.
    private var pendingPage: Dashboard.Page?
    /// Why the last stream ended, shown until dismissed.
    private var lastEnded: String?
    private var crashes = 0
    private var watchdogArmed = false
    private var doneDismissScheduled = false
    private var soundApps: (apps: [SoundApps.App], at: Date)?

    /// nil: use the native pages (asked for, or the page isn't there).
    init?(dashboard: Dashboard, page: Dashboard.Page) {
        let env = ProcessInfo.processInfo.environment
        if env["BB1_NATIVE_DASHBOARD"] == "1" || UserDefaults.standard.bool(forKey: "bb1.nativeDashboard") {
            Log.info("dashboard: native (asked for with BB1_NATIVE_DASHBOARD or bb1.nativeDashboard)")
            return nil
        }
        let file = WebDashboard.pageFile()
        let html = file.flatMap { try? Data(contentsOf: $0) }
        let query = page == .settings ? "?page=settings" : ""
        if let dev = env["BB1_UI_URL"], !dev.isEmpty, let url = URL(string: dev + query) {
            startURL = url
            Log.info("dashboard: web UI from \(dev)")
        } else if let file, html != nil {
            startURL = URL(string: "bb1://localhost/" + query)!
            Log.info("dashboard: web UI from \(file.path)")
        } else {
            Log.info("dashboard: native (apps/ui's page isn't in this build: cd apps/ui && bun install && bun run build)")
            return nil
        }
        self.dashboard = dashboard
        server = PageServer(html: html)
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(server, forURLScheme: "bb1")
        webView = DashboardWebView(frame: .zero, configuration: config)
        super.init()
        server.preview = { [weak self] name in self?.previewJPEG(name) }
        webView.configuration.userContentController.add(MessageRelay(self), name: "bb1")
        webView.navigationDelegate = self
        // The page paints its own background; until it does, the window's shows through (no white flash).
        // (Key-value coding finds WebKit's _setDrawsBackground:; checked first, as a missing key would crash.)
        if webView.responds(to: NSSelectorFromString("_setDrawsBackground:")) || webView.responds(to: NSSelectorFromString("setDrawsBackground:")) {
            webView.setValue(false, forKey: "drawsBackground")
        }
        // The page goes under the title bar on purpose: WebKit shouldn't push it down.
        if webView.responds(to: NSSelectorFromString("_setAutomaticallyAdjustsContentInsets:")) {
            webView.setValue(false, forKey: "automaticallyAdjustsContentInsets")
        }
        webView.underPageBackgroundColor = WebDashboard.background
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        // A file dropped on the window would replace the page with it.
        webView.unregisterDraggedTypes()
        // bb1 takes it instead (the page isn't told where files are), and tells the page where the pointer is.
        webView.registerForDraggedTypes(DroppedFiles.types)
        webView.onDrag = { [weak self] in self?.drag($0, at: $1, count: $2) }
        // Safari's Web Inspector, for copies built from source.
        if BB1.build == 0 { webView.isInspectable = true }
        for name in [Updater.changed, HostUpdates.changed, HostPreviews.changed, MicDriver.changed, FileDesk.changed] {
            NotificationCenter.default.addObserver(self, selector: #selector(somethingChanged), name: name, object: nil)
        }
    }

    /// The bundled page, or for `swift run` and other copies outside bb1.app, the UI's build in the source tree.
    static func pageFile() -> URL? {
        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "ui") { return url }
        // An installed bb1.app without its page is broken; better the native pages than some stray file.
        guard !Bundle.main.bundlePath.hasSuffix(".app") else { return nil }
        let fm = FileManager.default
        for start in [Bundle.main.bundleURL, URL(fileURLWithPath: #filePath)] {
            var dir = start.standardizedFileURL
            for _ in 0..<8 {
                for candidate in ["apps/ui/dist/index.html", "ui/dist/index.html"] {
                    let url = dir.appendingPathComponent(candidate)
                    if fm.fileExists(atPath: url.path) { return url }
                }
                dir = dir.deletingLastPathComponent()
            }
        }
        return nil
    }

    /// Fills the whole window, behind the see-through title bar with the window buttons. A web view takes the
    /// clicks there, so the page passes them on (dragWindow, zoomWindow).
    func install(in content: NSView, window: NSWindow) {
        window.backgroundColor = WebDashboard.background
        webView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.topAnchor.constraint(equalTo: content.topAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        webView.load(URLRequest(url: startURL))
    }

    /// Back to the native pages: let go of everything.
    func remove() {
        NotificationCenter.default.removeObserver(self)
        ready = false
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "bb1")
        webView.stopLoading()
        webView.removeFromSuperview()
    }

    func focus() { webView.window?.makeFirstResponder(webView) }

    /// The window came up: send the state now, and make sure the page starts.
    func windowShown() {
        refresh()
        guard !ready, !watchdogArmed else { return }
        watchdogArmed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self else { return }
            self.watchdogArmed = false
            if !self.ready { self.fallBack("the web UI didn't start within 10 s") }
        }
    }

    /// Open or close the page's Settings (it keeps track of that itself).
    func show(_ page: Dashboard.Page) {
        guard ready else { pendingPage = page; return }
        webView.evaluateJavaScript("window.bb1Show && window.bb1Show('\(page == .settings ? "settings" : "computers")')", completionHandler: nil)
    }

    func show(message: String) {
        lastEnded = message
        setNeedsPush()
    }

    /// Keep the screenshots and builds coming (as ComputersPage.reload does), then send the state.
    func refresh() {
        guard let dashboard else { return }
        var previewTargets: [ClientTarget] = []
        for e in dashboard.directory.entries where e.online {
            guard let target = ComputersPage.target(for: e) else { continue }
            if HostPreviews.canPreview(target, build: HostUpdates.shared.builds[e.name]) { previewTargets.append(target) }
            HostUpdates.shared.refresh(target)
        }
        if dashboard.window.isVisible { HostPreviews.shared.keepFresh(previewTargets) }
        push()
    }

    @objc private func somethingChanged() { setNeedsPush() }

    /// Several changes at once (a burst of screenshots) become one push.
    private func setNeedsPush() {
        guard !pushQueued else { return }
        pushQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.pushQueued = false
            self?.push()
        }
    }

    private func push() {
        guard ready, let dashboard, dashboard.window.isVisible || lastState == nil, let json = stateJSON(),
              json != lastState else { return }
        lastState = json
        webView.evaluateJavaScript("window.bb1Receive && window.bb1Receive({type:'state',state:\(json)})", completionHandler: nil)
    }

    private func fallBack(_ why: String) {
        DispatchQueue.main.async { [weak self] in self?.dashboard?.fallBackToNative(why) }
    }

    // MARK: Loading

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    private func failed(_ error: Error) {
        let e = error as NSError
        // A load replaced by another one isn't a failure.
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        fallBack("the web UI didn't load (\(error.localizedDescription))")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        lastState = nil
        crashes += 1
        Log.info("dashboard: the web view's process ended (\(crashes) time\(crashes == 1 ? "" : "s"))")
        if crashes >= 3 { fallBack("the web UI keeps crashing"); return }
        webView.load(URLRequest(url: startURL))
    }

    /// bb1://localhost/preview/<name>: the shown name back to the Mac, and its last screenshot.
    private func previewJPEG(_ name: String) -> Data? {
        guard let e = entry(named: name) else { return nil }
        return HostPreviews.shared.jpeg(for: e.name)
    }

    /// Files over the window: `window.bb1Drop` (apps/ui/src/types.ts, DropEvent).
    private func drag(_ kind: String, at p: CGPoint?, count: Int) {
        var e = "kind:'\(kind)'"
        if let p { e += ",x:\(Int(p.x)),y:\(Int(p.y)),count:\(count)" }
        webView.evaluateJavaScript("window.bb1Drop && window.bb1Drop({\(e)})", completionHandler: nil)
        if kind == "drop" { setNeedsPush() }
    }

    // MARK: Commands (apps/ui/src/types.ts, Command)

    fileprivate func received(_ body: Any) {
        var command = body as? [String: Any]
        if command == nil, let text = body as? String, let data = text.data(using: .utf8) {
            command = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        guard let command, let cmd = command["cmd"] as? String else {
            Log.info("dashboard: a message from the page that isn't a command")
            return
        }
        perform(cmd, command)
        setNeedsPush()
    }

    private func perform(_ cmd: String, _ c: [String: Any]) {
        guard let dashboard, let app = dashboard.delegate else { return }
        let str = { (key: String) -> String in c[key] as? String ?? "" }
        let flag = { (key: String) -> Bool in c[key] as? Bool ?? false }
        let viewer = (c["id"] as? Int).map { UInt32(truncatingIfNeeded: $0) }
        switch cmd {
        case "ready":
            if !ready { Log.info("dashboard: web UI ready") }
            ready = true
            lastState = nil
            if let page = pendingPage {
                pendingPage = nil
                show(page)
            }
        case "connect":
            connect(address: str("address"), label: str("label"))
        case "disconnect":
            app.cancelConnecting() // once it's connected, its own window has Disconnect
        case "sendCode":
            app.answerCode(str("code").isEmpty ? nil : str("code"))
        case "look":
            guard let e = entry(named: str("name")), let width = c["width"] as? Int else { break }
            HostPreviews.shared.look(at: e.name, width: width)
        case "dragWindow":
            webView.dragWindow()
        case "zoomWindow":
            titleBarDoubleClicked(dashboard.window)
        case "setSharing":
            setSharing(flag("on"), confirmed: flag("confirmed"))
        case "setViewerAccess":
            if let viewer, let access = HostController.Access(rawValue: str("what")) {
                app.hostRole?.host.setAccess(access, flag("on"), viewer: viewer)
            }
        case "disconnectViewer":
            if let viewer { app.hostRole?.host.disconnect(viewer: viewer) }
        case "setSettings":
            guard let s = c["settings"] as? [String: Any] else { break }
            if let on = s["allowTailscale"] as? Bool { app.updateSettings { $0.allowTailscale = on } }
            if let on = s["allowPairing"] as? Bool { app.updateSettings { $0.allowPairing = on } }
            if let on = s["nightly"] as? Bool {
                app.updateSettings { $0.nightly = on }
                Updater.shared.check()
            }
            if let on = s["sharing"] as? Bool { setSharing(on) }
            if let on = s["receiveFiles"] as? Bool { app.updateSettings { $0.receiveFiles = on } }
        case "pickFiles":
            FileDesk.shared.pick(to: str("to"))
        case "sendFiles":
            FileDesk.shared.sendHeld(to: str("to"))
        case "forgetDropped":
            FileDesk.shared.forgetHeld()
        case "cancelTransfer":
            FileDesk.shared.files.cancel(str("id"))
        case "clearTransfer":
            FileDesk.shared.files.clear(str("id"))
        case "retryTransfer":
            FileDesk.shared.files.retry(str("id"))
        case "showTransfer":
            FileDesk.shared.showTransfer(str("id"))
        case "openFolder":
            FileDesk.shared.openFolder()
        case "chooseFolder":
            FileDesk.shared.chooseFolder { [weak self] folder in
                self?.dashboard?.delegate?.updateSettings { $0.filesFolder = folder == FileDesk.usualFolder ? nil : folder }
                self?.setNeedsPush()
            }
        case "resetFolder":
            app.updateSettings { $0.filesFolder = nil }
        case "openLogs":
            NSWorkspace.shared.open(WebDashboard.logDir)
        case "dismissEnded":
            lastEnded = nil
        case "update":
            // The header's pill, as ComputersPage.pillClicked.
            let updater = Updater.shared
            if updater.state.busy || !dashboard.updatingHosts.isEmpty { break }
            if let r = updater.latest, r.build > BB1.build {
                dashboard.updateEverything(r)
            } else if updater.justUpdated != nil {
                updater.dismissJustUpdated()
            }
        case "updateComputer":
            guard let e = entry(named: str("name")), let latest = Updater.shared.latest,
                  let target = ComputersPage.target(for: e) else { break }
            HostUpdates.shared.update(target, to: latest.build)
        case "checkUpdates":
            Updater.shared.check(userInitiated: true)
        case "dismissUpdate":
            Updater.shared.dismissJustUpdated()
        case "forgetComputer":
            guard let host = entry(named: str("name"))?.known else { break }
            KnownHost.store.save(KnownHost.store.load().filter { $0.hostId != host.hostId })
            dashboard.directory.rebuild()
        case "renameComputer":
            guard let e = entry(named: str("name")) else { break }
            let new = str("newName").trimmingCharacters(in: .whitespacesAndNewlines)
            MacNames.custom[e.name] = new.isEmpty || new == e.name ? nil : new
        case "setRoute":
            guard let e = entry(named: str("name")) else { break }
            ComputersPage.preferHome[e.name] = str("route") == "home"
        case "cancelPairing":
            app.hostRole?.host.cancelPairing()
        case "forgetPaired":
            // The page asked first.
            PairedDevice.store.save([])
            Log.info("host: forgot all paired devices")
        case "setMuted":
            let id = str("id")
            var muted = Set(app.settings.mutedApps)
            if flag("muted") { muted.insert(id) } else { muted.remove(id) }
            let ids = SoundApps.all.map { $0.id }.filter { muted.contains($0) }
            app.updateSettings { $0.mutedApps = ids }
        case "fixPermission":
            if str("which") == "screenRecording" { Permissions.fixScreenRecording() } else { Permissions.fixAccessibility() }
        case "installMic":
            MicDriver.install()
        case "removeMic":
            MicDriver.remove()
        case "setApp":
            guard let a = c["app"] as? [String: Any] else { break }
            if let on = a["openAtLogin"] as? Bool { app.setStartsAtLogin(on) }
            if let on = a["keepRunning"] as? Bool { app.updateSettings { $0.keepRunning = on } }
            if let dock = a["dock"] as? String, let icon = DockIcon.allCases.first(where: { WebDashboard.name(of: $0) == dock }) {
                app.updateSettings { $0.dockIcon = icon }
                app.refreshDock()
            }
        default:
            Log.info("dashboard: unknown command \(cmd) from the page")
        }
    }

    /// A Mac by the name the page shows (yours for it, or its own).
    private func entry(named name: String) -> HostDirectory.Entry? {
        let entries = dashboard?.directory.entries ?? []
        return entries.first { MacNames.display($0.name) == name } ?? entries.first { $0.name == name }
    }

    /// A tile's Connect (its address is the Mac's own name), or an address typed by hand
    /// (as ComputersPage.connectByAddress).
    private func connect(address: String, label: String) {
        guard let app = dashboard?.delegate else { return }
        lastEnded = nil
        let entries = dashboard?.directory.entries ?? []
        if let e = entries.first(where: { $0.name == address }) ?? (label.isEmpty ? nil : entry(named: label)) {
            if let target = ComputersPage.target(for: e) { app.connect(target) }
            return
        }
        var options = ClientOptions()
        options.host = address.trimmingCharacters(in: .whitespaces)
        guard let target = options.target() else {
            lastEnded = "That address doesn't look right."
            return
        }
        app.connect(target)
    }

    private func setSharing(_ on: Bool, confirmed: Bool = false) {
        guard let app = dashboard?.delegate else { return }
        if on, let host = app.hostRole?.host, host.status().listenerError != nil {
            // "Try again" after sharing failed to start listening: start it afresh.
            app.setHosting(false)
            app.setHosting(true)
        } else {
            app.setHosting(on, confirmed: confirmed)
        }
    }

    private static func name(of icon: DockIcon) -> String {
        switch icon {
        case .always: return "always"
        case .whileWindowOpen: return "open"
        case .never: return "never"
        }
    }

    // MARK: State (apps/ui/src/types.ts, State)

    private func stateJSON() -> String? {
        guard let dashboard, let app = dashboard.delegate else { return nil }
        let s = app.settings
        let build = BB1.shortName
        let computers: [[String: Any]] = dashboard.directory.entries.map { self.computer($0) }
        var state: [String: Any] = [
            "platform": "mac",
            "me": DeviceIdentity.name,
            "build": build,
            "tailscaleRunning": dashboard.directory.hasTailscale,
            "computers": computers,
            "stream": stream(app) ?? NSNull() as Any,
            "frame": frame(dashboard.window),
            "sharing": sharing(app),
            "settings": [
                "sound": true, "clipboard": true, "modifierLayout": "standard", // the Mac has no "Connecting" settings
                "allowTailscale": s.allowTailscale, "allowPairing": s.allowPairing,
                "sharing": app.isHosting, "nightly": s.nightly, "receiveFiles": s.receiveFiles,
            ] as [String: Any],
            "files": FileDesk.shared.state(isDefault: s.filesFolder == nil),
            "logDir": WebDashboard.logDir.path,
            "updateStatus": updateStatus(s),
            "pairedCount": PairedDevice.store.load().count,
            "mutedApps": mutedApps(s),
            "app": ["openAtLogin": app.startsAtLogin, "keepRunning": s.keepRunning, "dock": WebDashboard.name(of: s.dockIcon)] as [String: Any],
        ]
        if let lastEnded { state["lastEnded"] = lastEnded }
        if let pill = updatePill() { state["update"] = pill }
        if let mic = MicDriver.status {
            var m: [String: Any] = ["state": mic.state]
            if let error = mic.error { m["error"] = error }
            state["mic"] = m
        }
        if app.isHosting {
            var permissions: [String: Any] = ["screenRecording": Permissions.screenRecording, "accessibility": Permissions.accessibility,
                                              "accessibilityName": Permissions.controlName]
            if let steps = Permissions.controlSteps { permissions["accessibilitySteps"] = steps }
            state["permissions"] = permissions
        }
        guard JSONSerialization.isValidJSONObject(state),
              let data = try? JSONSerialization.data(withJSONObject: state) else {
            Log.info("dashboard: couldn't encode the state for the page")
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// The stream on its way (see the top of this file).
    private func stream(_ app: DashboardDelegate) -> Any? {
        guard let c = app.connecting else { return nil }
        let name = MacNames.display(c.label)
        var stream: [String: Any] = ["label": name, "status": c.status, "connected": c.connected]
        if c.asksForCode { stream["askingCode"] = name }
        return stream
    }

    /// Where the window buttons are, so the page's top row lines up with them and stays clear of them.
    private func frame(_ window: NSWindow) -> [String: Any] {
        guard !window.styleMask.contains(.fullScreen), let m = TitleBar.metrics(in: webView) else { return [:] }
        return ["left": Double(m.afterButtons.rounded()) - 8, "middle": Double(m.centerFromTop.rounded())]
    }

    /// What a double click on a title bar does on this Mac (System Settings → Desktop & Dock).
    private func titleBarDoubleClicked(_ window: NSWindow) {
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
    }

    /// One tile (as ComputersPage.model).
    private func computer(_ e: HostDirectory.Entry) -> [String: Any] {
        let target = ComputersPage.target(for: e)
        let pairing: Bool = { if case .code? = target?.auth { return true }; return false }()
        let phase = HostUpdates.shared.phases[e.name]
        let updating = phase.map { !$0.finished } ?? false
        var c: [String: Any] = ["name": MacNames.display(e.name), "online": e.online, "quiet": !pairing, "canRename": true]
        // The page connects by this; it's the Mac's own name, turned back into a target on "connect".
        if e.online, target != nil, !updating { c["address"] = e.name }
        if e.online, let ms = HostPreviews.shared.latencyMs[e.name], ms.isFinite { c["latencyMs"] = ms }
        if let preview = HostPreviews.shared.preview(for: e.name) {
            c["previewVersion"] = Int(preview.at.timeIntervalSince1970 * 1000)
            if !e.online { c["previewAgo"] = ComputersPage.ago(preview.at) }
        }
        if e.known != nil { c["canForget"] = true }
        if e.lan != nil && e.tailscaleIP != nil {
            c["routes"] = ["home", "tailscale"]
            c["route"] = ComputersPage.usesTailscale(e) ? "tailscale" : "home"
        }
        if updating { c["updating"] = Dashboard.progress(of: phase) }
        if !updating, e.online, let latest = Updater.shared.latest, let target,
           let build = HostUpdates.shared.builds[e.name], build < latest.build, HostUpdates.canUpdate(target, build: build) {
            c["canUpdate"] = true
        }
        return c
    }

    private func sharing(_ app: DashboardDelegate) -> [String: Any] {
        guard let role = app.hostRole else { return ["state": "off", "viewers": [Any]()] }
        let status = role.host.status()
        var sharing: [String: Any] = [
            "state": status.listenerError == nil ? "on" : "failed",
            "viewers": status.viewers.map { v -> [String: Any] in
                ["id": Int(v.id), "name": v.name, "mouse": v.mouse, "keyboard": v.keyboard, "controller": v.controller]
            },
        ]
        if let error = status.listenerError { sharing["error"] = error }
        if let p = role.pairing { sharing["pairing"] = ["device": p.device, "code": p.code] }
        let addresses = HostRole.addresses().map { "\($0.1)\($0.0.hasPrefix("utun") ? " Tailscale" : "")" }.joined(separator: "   ")
        if !addresses.isEmpty { sharing["addresses"] = addresses }
        return sharing
    }

    /// The header's update button (as ComputersPage.reloadPill).
    private func updatePill() -> [String: Any]? {
        guard let dashboard else { return nil }
        let updater = Updater.shared
        switch updater.state {
        case .downloading(_, let p): return ["kind": "busy", "label": "Updating · \(Int(p * 100))%", "progress": p]
        case .installing: return ["kind": "busy", "label": "Installing…", "progress": 1.0]
        case .restarting: return ["kind": "busy", "label": "Restarting bb1…", "progress": 1.0]
        default: break
        }
        if !dashboard.updatingHosts.isEmpty {
            let names = dashboard.updatingHosts.sorted().map { MacNames.display($0) }
            let progress = dashboard.updateProgress ?? 0
            return ["kind": "busy", "label": "Updating \(ComputersPage.list(names)) · \(Int(progress * 100))%", "progress": progress]
        }
        if let r = updater.latest, r.build > BB1.build {
            if case .failed = updater.state { return ["kind": "failed", "label": "Update failed · Try again"] }
            var pill: [String: Any] = ["kind": "offer", "label": "Install Update"]
            let behind = dashboard.hostsBehind(r).map { MacNames.display($0.label) }
            if !behind.isEmpty { pill["also"] = behind }
            return pill
        }
        if updater.justUpdated != nil {
            dismissDoneLater()
            return ["kind": "done", "label": "Updated"]
        }
        return nil
    }

    /// "Updated" stays a few seconds once you can see it, then goes (as ComputersPage.fadeOutDonePill).
    private func dismissDoneLater() {
        guard !doneDismissScheduled, dashboard?.window.isVisible == true else { return }
        doneDismissScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            if Updater.shared.justUpdated != nil { Updater.shared.dismissJustUpdated() }
        }
    }

    /// Settings → Updates (as SettingsPage's row).
    private func updateStatus(_ s: AppSettings) -> [String: Any] {
        let updater = Updater.shared
        var text = "Up to date"
        var canCheck = true
        switch updater.state {
        case .idle: text = "Checks every few minutes"
        case .checking: text = "Checking…"; canCheck = false
        case .upToDate: text = "Up to date"
        case .available(let r): text = "\(r.title) is ready"; canCheck = false
        case .downloading(_, let p): text = "Downloading · \(Int(p * 100))%"; canCheck = false
        case .installing, .restarting: text = "Installing…"; canCheck = false
        case .failed(let message): text = message
        }
        if case .upToDate = updater.state, !s.nightly, (updater.latest?.build ?? 0) < BB1.build {
            // Moved from Nightly to Stable: nothing older is installed, the next release replaces this.
            text = "Newer than the latest release; the next one replaces it"
        }
        if !updater.canUpdate { text = "Development copy, doesn't update itself"; canCheck = false }
        return ["text": text, "canCheck": canCheck]
    }

    /// "Don't share sound from": the apps on this Mac (looked up at most every 30 s).
    private func mutedApps(_ s: AppSettings) -> [[String: Any]] {
        if soundApps == nil || Date().timeIntervalSince(soundApps!.at) > 30 {
            soundApps = (SoundApps.installed().map { $0.app }, Date())
        }
        let muted = Set(s.mutedApps)
        return (soundApps?.apps ?? []).map { ["id": $0.id, "name": $0.name, "muted": muted.contains($0.id)] }
    }
}

/// Serves the page and the screenshots on bb1://localhost/.
private final class PageServer: NSObject, WKURLSchemeHandler {
    let html: Data?
    /// A Mac's last screenshot by its shown name (JPEG).
    var preview: ((String) -> Data?)?

    init(html: Data?) { self.html = html }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        // `path` comes percent-decoded ("/preview/Ana's MacBook").
        let path = url.path
        var body: Data?
        var type = "text/html; charset=utf-8"
        var cache = "no-cache"
        if path.hasPrefix("/preview/") {
            body = preview?(String(path.dropFirst("/preview/".count)))
            type = "image/jpeg"
            cache = "max-age=31536000" // the URL changes with every new screenshot
        } else if path.isEmpty || path == "/" || path == "/index.html" {
            body = html
        }
        let headers = ["Content-Type": body == nil ? "text/plain" : type, "Cache-Control": cache,
                       "Content-Length": String(body?.count ?? 0)]
        guard let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: "HTTP/1.1",
                                             headerFields: headers) else {
            urlSchemeTask.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(body ?? Data())
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        // Every request is answered at once in `start`, so there's nothing left to stop.
    }
}

/// The page's messages, without the content controller keeping the dashboard alive (it holds handlers strongly).
private final class MessageRelay: NSObject, WKScriptMessageHandler {
    weak var target: WebDashboard?

    init(_ target: WebDashboard) { self.target = target }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.received(message.body)
    }
}

/// The page is the app: no Reload / Back in its right-click menu.
private final class DashboardWebView: WKWebView {
    /// Files over the window: "over", "leave" or "drop", where in the page, and how many.
    var onDrag: ((String, CGPoint?, Int) -> Void)?
    private var dragged = 0

    private func place(_ info: NSDraggingInfo) -> CGPoint {
        let p = convert(info.draggingLocation, from: nil)
        return isFlipped ? p : CGPoint(x: p.x, y: bounds.height - p.y)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dragged = DroppedFiles.count(sender)
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard dragged > 0 else { return [] }
        onDrag?("over", place(sender), dragged)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dragged = 0
        onDrag?("leave", nil, 0)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { dragged > 0 }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let p = place(sender), n = dragged
        dragged = 0
        let taken = DroppedFiles.take(sender) { [weak self] paths in
            FileDesk.shared.dropped(paths)
            self?.onDrag?(paths.isEmpty ? "leave" : "drop", p, n)
        }
        if !taken { onDrag?("leave", nil, 0) }
        return taken
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {}
    override func draggingEnded(_ sender: NSDraggingInfo) {}

    private var press: NSEvent?

    override func mouseDown(with event: NSEvent) {
        press = event
        super.mouseDown(with: event)
    }

    /// The page got a press on its top: from here on it moves the window (unless the button is up again).
    func dragWindow() {
        guard let press, NSEvent.pressedMouseButtons & 1 != 0 else { return }
        window?.performDrag(with: press)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        menu.removeAllItems()
        super.willOpenMenu(menu, with: event)
    }
}
