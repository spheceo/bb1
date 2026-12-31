import AppKit
import BB1Core

enum AppMode: String, Codable {
    case host, client
}

enum DockIcon: String, Codable, CaseIterable {
    case always, whileWindowOpen, never

    var title: String {
        switch self {
        case .always: return "Always"
        case .whileWindowOpen: return "Only While a Window Is Open"
        case .never: return "Never (Menu Bar Only)"
        }
    }
}

/// ~/Library/Application Support/bb1/settings.json
struct AppSettings: Codable {
    var mode: AppMode?
    var dockIcon: DockIcon = .whileWindowOpen
    /// Closing windows leaves bb1 running in the menu bar until Quit.
    var keepRunning = true
    /// Host: devices on this Mac's Tailscale account can connect without pairing.
    var allowTailscale = true
    /// Host: new Macs can pair with a 6-digit code shown on this screen.
    var allowPairing = true
    /// Share this Mac (run the host). nil = decide from the older `mode` setting.
    var hosting: Bool?
    /// Update channel: true = Nightly (whatever is newest, GitHub pre-releases included), false = Stable (releases only).
    var nightly = false
    /// Host: bundle ids of apps whose sound isn't shared (see SoundApps). Their windows still are.
    var mutedApps = SoundApps.mutedByDefault
    /// Take files from the other computers, and where they're saved (nil: Downloads/bb1).
    var receiveFiles = true
    var filesFolder: String?

    enum CodingKeys: String, CodingKey {
        case mode, dockIcon, keepRunning, allowTailscale, allowPairing, hosting, mutedApps, receiveFiles, filesFolder
        case nightly = "testBuilds" // its name before nightlies, kept so the choice carries over
    }

    var isHosting: Bool { hosting ?? (mode == .host) }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(AppMode.self, forKey: .mode)
        dockIcon = try c.decodeIfPresent(DockIcon.self, forKey: .dockIcon) ?? .whileWindowOpen
        keepRunning = try c.decodeIfPresent(Bool.self, forKey: .keepRunning) ?? true
        allowTailscale = try c.decodeIfPresent(Bool.self, forKey: .allowTailscale) ?? true
        allowPairing = try c.decodeIfPresent(Bool.self, forKey: .allowPairing) ?? true
        hosting = try c.decodeIfPresent(Bool.self, forKey: .hosting)
        nightly = try c.decodeIfPresent(Bool.self, forKey: .nightly) ?? false
        mutedApps = (try? c.decodeIfPresent([String].self, forKey: .mutedApps)) ?? SoundApps.mutedByDefault
        receiveFiles = try c.decodeIfPresent(Bool.self, forKey: .receiveFiles) ?? true
        filesFolder = try c.decodeIfPresent(String.self, forKey: .filesFolder)
    }

    private static var url: URL { BB1.supportDirectory().appendingPathComponent("settings.json") }

    static func load() -> AppSettings {
        guard let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return s
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        try? encoder.encode(self).write(to: AppSettings.url, options: .atomic)
    }
}

/// One app. It can share this Mac (host) and connect to other Macs (client) at the same time,
/// like Parsec. The menu bar icon is always there; the Dock icon follows the setting.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate, DashboardDelegate {
    private(set) var settings = AppSettings.load()
    private let forcedMode: AppMode?
    private let hostOptions: HostOptions
    private let clientOptions: ClientOptions
    private var statusItem: NSStatusItem!
    private(set) var hostRole: HostRole?
    private var clientRole: ClientRole!
    private var dashboard: Dashboard!
    private weak var streamMenu: NSMenu?
    /// The menu bar menu while it's open, so news (a new build) shows up without reopening it.
    private weak var openStatusMenu: NSMenu?

    init(forcedMode: AppMode?, hostOptions: HostOptions, clientOptions: ClientOptions) {
        self.forcedMode = forcedMode
        self.hostOptions = hostOptions
        self.clientOptions = clientOptions
    }

    /// Started by launchd at login (no window then), or opened by the user.
    private var launchedAtLogin: Bool { Installer.launchedByLaunchd }

    var isHosting: Bool { hostRole != nil }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let hosting = forcedMode.map { $0 == .host } ?? settings.isHosting
        Log.setup(hosting ? "host" : "client")
        Log.info("app: starting bb1 v\(BB1.version) (build \(BB1.build))\(hosting ? ", sharing this Mac" : "")")
        LogService.shared.start()
        if Installer.offerMoveIfNeeded() { return }
        Installer.takeOver()
        buildMainMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        // The menu bar icon shows update progress (this Mac's and your other Macs').
        for name in [Updater.changed, HostUpdates.changed] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.updateIcon()
                if let menu = self.openStatusMenu { self.menuNeedsUpdate(menu) }
            }
        }
        NotificationCenter.default.addObserver(forName: FileDesk.changed, object: nil, queue: .main) { [weak self] _ in
            self?.updateIcon()
        }
        // Files dropped on the menu bar icon (its window passes drags on to its delegate).
        statusItem.button?.window?.registerForDraggedTypes(DroppedFiles.types)
        statusItem.button?.window?.delegate = self
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self?.updateDock() }
            }
        }

        dashboard = Dashboard(delegate: self)
        let desk = FileDesk.shared
        desk.directory = dashboard.directory
        desk.host = { [weak self] in self?.hostRole?.host }
        desk.askWho = { [weak self] in self?.askWho() }
        desk.start()
        // "Send with bb1" on files in Finder (Info.plist, NSServices).
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        let role = ClientRole(options: clientOptions)
        role.onChange = { [weak self] in self?.updateIcon(); self?.dashboard.refresh(); self?.noteStreams() }
        // (Not while files are on their way.)
        role.keepRunning = { [weak self] in self?.settings.keepRunning != false || !FileDesk.shared.underWay.isEmpty }
        role.showDashboard = { [weak self] message in self?.dashboard.show(.computers, message: message) }
        role.hideDashboard = { [weak self] in self?.dashboard.hide() }
        role.dashboardShowsConnecting = { [weak self] in self?.dashboard.showsConnecting ?? false }
        clientRole = role
        dashboard.onClosed = { [weak self] in
            self?.clientRole.cancelConnecting() // closed while it was connecting: never mind, then
            self?.clientRole.windowsClosed()
        }

        if hosting { startHost() }
        Updater.shared.windowOpen = { [weak self] in self?.dashboard.window.isVisible ?? false }
        Updater.shared.start()
        if Updater.shared.justUpdated != nil { celebrateUpdate() }
        // After an update, come back the way it was (window open or just the menu bar icon).
        let showWindow = Updater.shared.justUpdated?.windowOpen ?? !launchedAtLogin
        if clientOptions.host != nil {
            role.start()
        } else if showWindow {
            dashboard.show()
        }
        updateIcon()
        updateDock()
    }

    func applicationWillTerminate(_ notification: Notification) { FileDesk.shared.files.stop() }

    /// Files take only what the line has to spare while a stream is running, here or from here.
    private func noteStreams() {
        FileDesk.shared.files.streaming = clientRole?.isActive == true || hostRole?.hasClient == true
    }

    // MARK: Files from Finder and the menu bar

    @objc func sendWithBB1(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else {
            error.pointee = "bb1 can only send files and folders." as NSString
            return
        }
        FileDesk.shared.hold(urls.map(\.path))
    }

    @objc func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { DroppedFiles.count(sender) > 0 ? .copy : [] }

    @objc func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        DroppedFiles.take(sender) { FileDesk.shared.hold($0) }
    }

    /// The main window asks who the held files are for; without its page, a menu does.
    private func askWho() {
        if dashboard.asksWho { dashboard.show(.computers); return }
        let menu = NSMenu()
        menu.addItem(withTitle: "Send to", action: nil, keyEquivalent: "")
        for r in FileDesk.shared.recipients() {
            let item = NSMenuItem(title: r.name, action: #selector(sendHeld(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = r.id
            menu.addItem(item)
        }
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            if !menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) { FileDesk.shared.forgetHeld() }
        }
    }

    @objc private func sendHeld(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { FileDesk.shared.sendHeld(to: id) }
    }

    @objc private func sendFiles(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { FileDesk.shared.pick(to: id) }
    }

    @objc private func openReceived() { FileDesk.shared.openFolder() }

    @objc private func cancelTransfer(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { FileDesk.shared.files.cancel(id) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { dashboard.show() }
        return true
    }

    // MARK: DashboardDelegate

    func updateSettings(_ change: (inout AppSettings) -> Void) {
        var fresh = AppSettings.load()
        change(&fresh)
        fresh.save()
        settings = fresh
        hostRole?.host.setMutedApps(fresh.mutedApps) // does nothing unless the list changed
        FileDesk.shared.settingsChanged(fresh) // nor does this
    }

    func connect(_ target: ClientTarget) { clientRole.connect(target) }

    var connecting: ConnectingStream? { clientRole?.connecting }

    func showConnectingWindow() { clientRole?.showConnectingWindow() }

    func cancelConnecting() { clientRole.cancelConnecting() }

    func answerCode(_ code: String?) { clientRole.answerCode(code) }

    func refreshDock() { updateDock() }

    func setHosting(_ on: Bool, confirmed: Bool) {
        if on == isHosting { return }
        if on {
            updateSettings { $0.hosting = true }
            // A shared Mac has to come back after a restart (and after a crash).
            if Installer.isInstalledApp && !LoginItem.isOn { LoginItem.set(true) }
            Log.setup("host")
            startHost()
        } else {
            if !confirmed, hostRole?.hasClient == true {
                let alert = NSAlert()
                alert.messageText = "Stop sharing this Mac?"
                alert.informativeText = "Another Mac is connected right now. It will be disconnected, and this Mac can't be reached until you share it again."
                alert.addButton(withTitle: "Stop Sharing")
                alert.addButton(withTitle: "Cancel")
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            updateSettings { $0.hosting = false }
            hostRole?.stop()
            hostRole = nil
            Log.setup("client")
        }
        noteStreams()
        updateIcon()
        dashboard.refresh()
    }

    private func startHost() {
        let role = HostRole(options: hostOptions)
        role.onChange = { [weak self] in
            guard let self else { return }
            self.updateIcon()
            self.dashboard.refresh()
            self.noteStreams()
            // A viewer joining or leaving shows up in the menu if it's open.
            if let menu = self.openStatusMenu { self.menuNeedsUpdate(menu) }
        }
        role.showDashboard = { [weak self] in self?.dashboard.show(.settings) }
        role.host.files = FileDesk.shared.files
        hostRole = role
        role.start()
    }

    var startsAtLogin: Bool { LoginItem.isOn }

    func setStartsAtLogin(_ on: Bool) { LoginItem.set(on) }

    // MARK: Menu bar

    /// Plays once after bb1 restarts into a new build (see `celebrateUpdate`).
    private var celebration: Timer?

    private func updateIcon() {
        guard let button = statusItem?.button, celebration == nil else { return }
        button.toolTip = nil
        if let progress = dashboard?.updateProgress {
            // One bar for the whole update: your other Macs first, then this one.
            button.image = MenuBarIcon.progress(progress)
            button.appearsDisabled = false
            button.toolTip = "Updating · \(Int(progress * 100))%"
        } else if let progress = FileDesk.shared.progress {
            button.image = MenuBarIcon.progress(progress, of: "sending files")
            button.appearsDisabled = false
            button.toolTip = FileDesk.shared.underWay.map { "\($0.name): \($0.status)" }.joined(separator: "\n")
        } else if hostRole?.hasProblem == true {
            button.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "bb1 needs attention")
            button.appearsDisabled = false
        } else {
            button.image = MenuBarIcon.image
            // Full strength while sharing or connected; dimmed when idle.
            button.appearsDisabled = !(isHosting || clientRole?.isActive == true)
        }
        button.title = ""
    }

    /// Just updated: the full progress bar becomes a checkmark, holds, then the usual mark comes back.
    private func celebrateUpdate() {
        guard let button = statusItem?.button else { return }
        let start = Date()
        func ease(_ t: Double) -> Double { let c = min(max(t, 0), 1); return c * c * (3 - 2 * c) }
        func phase(_ t: Double, _ from: Double, _ to: Double) -> Double { ease((t - from) / (to - from)) }
        button.appearsDisabled = false
        button.toolTip = "Updated to \(BB1.displayName)"
        celebration = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
            let t = Date().timeIntervalSince(start)
            button.image = MenuBarIcon.updated(bar: 1 - phase(t, 0.3, 0.6), check: phase(t, 0.6, 1.05),
                                               checkOpacity: 1 - phase(t, 2.6, 3.0), face: phase(t, 2.7, 3.1))
            guard t >= 3.1 else { return }
            timer.invalidate()
            self?.celebration = nil
            self?.updateIcon()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        openStatusMenu = menu
        // Opening the menu is a good moment to look for a new build (at most once a minute).
        Updater.shared.checkIfStale()
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === openStatusMenu { openStatusMenu = nil }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === streamMenu {
            clientRole.fillStreamMenu(menu)
            return
        }
        menu.removeAllItems()
        // Every item that does something has an icon; status lines don't.
        @discardableResult
        func action(_ title: String, _ symbol: String, _ selector: Selector?, key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(item)
            return item
        }
        func info(_ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        let open = action("Open bb1", "macwindow", #selector(openDashboard))
        open.attributedTitle = NSAttributedString(string: "Open bb1", attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])
        switch Updater.shared.state {
        case .available where dashboard.updatingHosts.isEmpty:
            action("Install Update", "arrow.down.circle", #selector(updateFromMenu))
        case .downloading(_, let p):
            info("Updating · \(Int(p * 100))%")
        case .installing, .restarting:
            info("Installing…")
        default:
            if dashboard.pendingRelease != nil { info("Updating your other computers…") }
        }
        menu.addItem(.separator())
        // Sharing and connection status only when there's something to say (Open bb1 covers connecting).
        let before = menu.numberOfItems
        hostRole?.addItems(to: menu)
        clientRole.addItems(to: menu)
        if menu.numberOfItems > before { menu.addItem(.separator()) }

        // Files: to anyone who's there, connected or not.
        for t in FileDesk.shared.underWay.prefix(5) {
            let item = action("\(t.name) · \(Int(t.fraction * 100))%", t.incoming ? "arrow.down.circle" : "arrow.up.circle", nil)
            let sub = NSMenu()
            for line in [t.status, t.total > 0 ? t.progress : ""] where !line.isEmpty {
                sub.addItem(withTitle: line, action: nil, keyEquivalent: "")
            }
            sub.addItem(.separator())
            let stop = NSMenuItem(title: "Cancel", action: #selector(cancelTransfer(_:)), keyEquivalent: "")
            stop.target = self
            stop.representedObject = t.id
            sub.addItem(stop)
            item.submenu = sub
        }
        let to = NSMenu()
        let there = FileDesk.shared.recipients()
        for r in there {
            let item = NSMenuItem(title: r.name, action: #selector(sendFiles(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = r.id
            to.addItem(item)
        }
        if there.isEmpty { to.addItem(withTitle: "Open bb1 on your other computer first", action: nil, keyEquivalent: "") }
        action("Send Files", "paperplane", nil).submenu = to
        action("Received Files", "folder", #selector(openReceived))
        menu.addItem(.separator())

        action("Share This Mac", "dot.radiowaves.left.and.right", #selector(toggleSharing)).state = isHosting ? .on : .off
        action("Settings…", "gearshape", #selector(openSettings), key: ",")
        if let hostRole {
            let more = NSMenu()
            more.addItem(hostRole.faultMenuItem())
            action("Diagnostics", "stethoscope", nil).submenu = more
        }
        menu.addItem(.separator())
        info("\(BB1.displayName)\(Updater.shared.justUpdated != nil ? " · just updated" : "")")
        action("Quit bb1", "xmark.square", #selector(NSApplication.terminate(_:)), key: "q").target = nil
    }

    @objc private func openDashboard() { dashboard.show(.computers) }
    /// Update from the menu bar without opening the window (your other Macs first, then this one).
    @objc private func updateFromMenu() {
        guard case .available(let r) = Updater.shared.state else { return }
        dashboard.updateEverything(r)
    }
    @objc private func openSettings() { dashboard.show(.settings) }
    @objc private func toggleSharing() { setHosting(!isHosting) }

    // MARK: Dock icon

    private func updateDock() {
        let windowOpen = NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.styleMask.contains(.titled) }
        let wantDock: Bool
        switch settings.dockIcon {
        case .always: wantDock = true
        case .whileWindowOpen: wantDock = windowOpen || NSApp.windows.contains { $0.isMiniaturized }
        case .never: wantDock = false
        }
        let policy: NSApplication.ActivationPolicy = wantDock ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if wantDock && windowOpen { NSApp.activate(ignoringOtherApps: true) }
    }

    private func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit bb1", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let streamItem = NSMenuItem()
        let stream = NSMenu(title: "Stream")
        stream.autoenablesItems = false
        stream.delegate = self
        streamItem.submenu = stream
        main.addItem(streamItem)
        streamMenu = stream
        NSApp.mainMenu = main
    }
}
