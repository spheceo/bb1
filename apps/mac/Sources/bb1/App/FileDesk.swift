import AppKit
import BB1Core
import Network
import UserNotifications

/// Files, as this Mac's windows and menus see them: who can be sent something right now, what's coming and
/// going, and the ways to start it (a drop, the menu bar, "Send with bb1" in Finder). The sending itself is
/// BB1Core's `Files`; the Rust app has the same in core/filedesk.rs and core/recipients.rs. Main thread only.
final class FileDesk: NSObject, UNUserNotificationCenterDelegate {
    static let shared = FileDesk()
    /// Posted (main thread) when a transfer moves on, or someone can be sent files or can't any more.
    static let changed = Notification.Name("bb1.files.changed")

    let files: Files
    /// Set by the app.
    weak var directory: HostDirectory?
    var host: () -> HostController? = { nil }
    /// Shows the main window, which asks who the held files are for.
    var askWho: () -> Void = {}

    /// Waiting for a computer to be picked.
    private(set) var held: [String] = []

    override private init() {
        files = Files(FileDesk.config(AppSettings.load()))
        super.init()
    }

    // MARK: Settings

    /// ~/Downloads/bb1
    static var usualFolder: String {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        return downloads.appendingPathComponent("bb1", isDirectory: true).path
    }

    private static func config(_ s: AppSettings) -> Files.Config {
        Files.Config(name: DeviceIdentity.name, deviceId: DeviceIdentity.id, folder: s.filesFolder ?? usualFolder,
                     receive: s.receiveFiles, allowTailscale: s.allowTailscale)
    }

    func settingsChanged(_ s: AppSettings) { files.configure(FileDesk.config(s)) }

    // MARK: Start

    func start() {
        files.displayName = { MacNames.display($0) }
        files.onChange = { [weak self] in DispatchQueue.main.async { self?.tell() } }
        files.onMilestone = { [weak self] t in DispatchQueue.main.async { self?.milestone(t) } }
        files.listen()
        if FileDesk.canNotify { UNUserNotificationCenter.current().delegate = self }
        // What came out of apps like Photos to be sent, the last time bb1 ran.
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: DroppedFiles.folder) }

        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: BB1.filesBonjourType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var found: [Peer] = []
            for r in results {
                guard case .service(let name, _, _, _) = r.endpoint, case .bonjour(let txt) = r.metadata,
                      let id = txt["id"], !id.isEmpty, id != DeviceIdentity.id else { continue }
                found.append(Peer(id: id, name: name, endpoints: [r.endpoint]))
            }
            self?.nearby = found
            self?.tell()
        }
        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state { Log.info("files: can't look for computers on the home network: \(error)") }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    private func tell() { NotificationCenter.default.post(name: FileDesk.changed, object: self) }

    // MARK: Who's there

    /// A computer where bb1 is open and takes files, and where it answers.
    private struct Peer {
        let id: String
        let name: String
        var endpoints: [NWEndpoint]
    }

    /// What a Tailscale address said when it was asked (`peer` nil: nobody there, or too old for files).
    private struct Answer {
        let peer: Peer?
        let port: UInt16
        let at: Date
    }

    private var browser: NWBrowser?
    private var nearby: [Peer] = []
    private var onTailscale: [String: Answer] = [:]
    private var asking = false
    /// Shared computers that said they take files (from their previews' connection), by device ID.
    private var takesFiles: [String: Bool] = [:]

    /// Who takes files on this Tailscale account? `ips`: the computers that are online there.
    func check(_ ips: [String]) {
        guard !asking else { return }
        asking = true
        let before = onTailscale, files = self.files
        DispatchQueue.global(qos: .utility).async {
            let answers = Locked<[String: Answer]>([:])
            DispatchQueue.concurrentPerform(iterations: ips.count) { i in
                let ip = ips[i]
                if let last = before[ip] {
                    // Same answer as last time while it's still there. One that couldn't may be updated by now.
                    if last.peer != nil ? HostDirectory.answers(ip, last.port) : Date().timeIntervalSince(last.at) < 30 {
                        answers.with { $0[ip] = last }
                        return
                    }
                }
                let found = files.identify(ip)
                let peer = found.flatMap { f -> Peer? in
                    guard f.takesFiles, !f.id.isEmpty, f.id != DeviceIdentity.id else { return nil }
                    return Peer(id: f.id, name: f.name, endpoints: [FileRoute.address(ip, f.port)])
                }
                answers.with { $0[ip] = Answer(peer: peer, port: found?.port ?? 0, at: Date()) }
            }
            DispatchQueue.main.async {
                self.asking = false
                let ids = { (a: [String: Answer]) in Set(a.values.compactMap { $0.peer?.id }) }
                let news = ids(self.onTailscale) != ids(answers.get)
                self.onTailscale = answers.get
                if news { self.tell() }
            }
        }
    }

    /// A shared computer said whether it takes files.
    func note(_ id: String, takesFiles: Bool) {
        guard !id.isEmpty, self.takesFiles[id] != takesFiles else { return }
        self.takesFiles[id] = takesFiles
        tell()
    }

    /// Every computer that takes files, home network first.
    private func peers() -> [Peer] {
        var out: [Peer] = []
        func add(_ p: Peer) {
            guard let i = out.firstIndex(where: { $0.id == p.id }) else { out.append(p); return }
            let here = out[i].endpoints
            out[i].endpoints = here + p.endpoints.filter { !here.contains($0) }
        }
        nearby.forEach(add)
        let entries = directory?.entries ?? []
        for (ip, answer) in onTailscale {
            guard let p = answer.peer else { continue }
            // Called what the list of computers calls it.
            add(Peer(id: p.id, name: entries.first { $0.tailscaleIP == ip }?.name ?? p.name, endpoints: p.endpoints))
        }
        // A shared one takes them where it's shared, too: maybe its firewall only lets that through.
        for e in entries where e.online {
            guard let k = e.known, takesFiles[k.hostId] == true else { continue }
            let there = e.onMyTailscale ? e.tailscaleIP.map { FileRoute.address($0, BB1.controlPort) } : nil
            add(Peer(id: k.hostId, name: k.name, endpoints: [e.lan, there].compactMap { $0 }))
        }
        return out
    }

    /// Every way in that this Mac has.
    private func routes(to p: Peer, _ known: [KnownHost], _ paired: [PairedDevice]) -> [FileRoute] {
        let mine = known.first { $0.hostId == p.id && !$0.secret.isEmpty }?.secret
        let theirs = paired.first { $0.id == p.id && !$0.secret.isEmpty }?.secret
        return p.endpoints.flatMap { e -> [FileRoute] in
            var out: [FileRoute] = []
            if let mine { out.append(FileRoute(endpoint: e, auth: .device(secret: mine))) }
            if let theirs { out.append(FileRoute(endpoint: e, auth: .host(secret: theirs))) }
            if case .hostPort(let host, _) = e, Tailscale.isTailscaleIP("\(host)") { out.append(FileRoute(endpoint: e, auth: .tailscale)) }
            return out
        }
    }

    /// The ways to reach a computer right now. Any thread but the main one.
    private func routesNow(_ id: String) -> [FileRoute] {
        DispatchQueue.main.sync {
            let known = KnownHost.store.load()
            return peers().first { $0.id == id }.map { routes(to: $0, known, PairedDevice.store.load()) } ?? []
        }
    }

    /// Everyone files can go to right now, by name.
    func recipients() -> [FileRecipient] {
        let known = KnownHost.store.load(), paired = PairedDevice.store.load()
        var out: [FileRecipient] = []
        let host = self.host()
        // The ones watching this Mac. They come and get them, so nothing on their side has to let this Mac in.
        for v in host?.fileViewers() ?? [] where !out.contains(where: { $0.id == v.id }) {
            let id = v.id
            let name = known.first { $0.hostId == id }?.name ?? paired.first { $0.id == id }?.name ?? v.name
            out.append(FileRecipient(id: id, name: MacNames.display(name), routes: { [weak self] in self?.routesNow(id) ?? [] },
                                     invite: { [weak host] offer in host?.offerFiles(offer, to: id) ?? false }))
        }
        for p in peers() where !out.contains(where: { $0.id == p.id }) && !routes(to: p, known, paired).isEmpty {
            let id = p.id
            let name = known.first { $0.hostId == id }?.name ?? p.name
            out.append(FileRecipient(id: id, name: MacNames.display(name), routes: { [weak self] in self?.routesNow(id) ?? [] }))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The computer a stream is connected to: the way that stream goes works for files too.
    func recipient(for connection: ClientConnection) -> FileRecipient {
        let peer = connection.peer.get
        return FileRecipient(id: peer.id, name: FileDesk.name(of: connection), routes: { [weak self, weak connection] in
            (connection?.fileRoutes() ?? []) + (self?.routesNow(peer.id) ?? [])
        })
    }

    static func name(of connection: ClientConnection) -> String {
        let peer = connection.peer.get
        let known = KnownHost.store.load().first { !peer.id.isEmpty && $0.hostId == peer.id }?.name
        return MacNames.display(known ?? (peer.name.isEmpty ? connection.label : peer.name))
    }

    // MARK: Sending

    func send(_ paths: [String], to id: String) {
        guard !paths.isEmpty else { return }
        guard let to = recipients().first(where: { $0.id == id }) else {
            Log.info("files: that computer isn't there any more; asking again")
            hold(paths)
            return
        }
        files.send(paths, to: to)
    }

    /// These came without saying who they're for: the main window asks.
    func hold(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        held = paths
        askWho()
        tell()
    }

    /// Dropped on the main window, which is asking already.
    func dropped(_ paths: [String]) { held = paths }

    func sendHeld(to id: String) {
        let paths = held
        held = []
        send(paths, to: id)
        tell()
    }

    func forgetHeld() {
        held = []
        tell()
    }

    /// Pick files in the usual window, then send them.
    func pick(for name: String, _ send: @escaping ([String]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.message = "Pick files or folders to send to \(name)"
        panel.prompt = "Send"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            if response == .OK { send(panel.urls.map(\.path)) }
        }
    }

    func pick(to id: String) {
        guard let to = recipients().first(where: { $0.id == id }) else { return }
        pick(for: to.name) { [weak self] in self?.send($0, to: id) }
    }

    // MARK: The folder

    private var folder: String { files.config.folder }

    func openFolder() {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: folder, isDirectory: true))
    }

    func chooseFolder(_ done: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        let there = FileManager.default.fileExists(atPath: folder)
        panel.directoryURL = URL(fileURLWithPath: there ? folder : (folder as NSString).deletingLastPathComponent)
        panel.message = "Save files from your other computers in"
        panel.prompt = "Choose"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            if response == .OK, let url = panel.url { done(url.path) }
        }
    }

    /// In Finder, selected.
    func show(_ path: String) {
        guard FileManager.default.fileExists(atPath: path) else { openFolder(); return }
        if path == folder { openFolder() } else { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    }

    func showTransfer(_ id: String) {
        if let path = files.transfers.first(where: { $0.id == id })?.path { show(path) }
    }

    // MARK: How it's going

    /// The ones still going, newest first.
    var underWay: [Transfer] { files.transfers.filter { !$0.over } }

    /// All of those as one number (nil: nothing's moving).
    var progress: Double? {
        let going = underWay
        return going.isEmpty ? nil : going.reduce(0) { $0 + $1.fraction } / Double(going.count)
    }

    /// apps/ui/src/types.ts, FilesState.
    func state(isDefault: Bool) -> [String: Any] {
        var state: [String: Any] = [
            "folder": FileStore.shortPath(folder),
            "isDefault": isDefault,
            "to": recipients().map { ["id": $0.id, "name": $0.name] },
            "transfers": files.transfers.filter { $0.phase != .cancelled }.map { t -> [String: Any] in
                var v: [String: Any] = ["id": t.id, "name": t.name, "peer": t.peer, "incoming": t.incoming,
                                        "phase": FileDesk.word(t.phase), "fraction": t.fraction, "status": t.status]
                if t.total > 0 { v["progress"] = t.progress }
                return v
            },
        ]
        if !held.isEmpty { state["sending"] = ["label": FileStore.label(held)] }
        return state
    }

    private static func word(_ phase: Transfer.Phase) -> String {
        switch phase {
        case .waiting: return "waiting"
        case .moving: return "moving"
        case .done: return "done"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    // MARK: Notifications

    /// (Outside an app, as with `swift run`, asking for them crashes.)
    private static var canNotify: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app") }

    private func milestone(_ t: Transfer) {
        tell()
        guard FileDesk.canNotify else { return }
        let center = UNUserNotificationCenter.current()
        guard t.over else {
            // Asked when the first one starts, so it's clear what for.
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
            return
        }
        // bb1's own windows show it.
        guard t.phase != .cancelled, !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = t.phase == .done && t.incoming ? "\(t.name) from \(t.peer)" : t.name
        content.body = t.status
        if t.incoming, t.phase == .done, let path = t.path { content.userInfo = ["path": path] }
        center.add(UNNotificationRequest(identifier: t.id, content: content, trigger: nil)) { error in
            if let error { Log.info("files: couldn't show a notification: \(error.localizedDescription)") }
        }
    }

    /// Clicked: show what came.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let path = response.notification.request.content.userInfo["path"] as? String
        DispatchQueue.main.async {
            if let path { self.show(path) }
            completionHandler()
        }
    }
}

/// Files dragged onto one of bb1's windows: from Finder, or from an app that only makes them when they're
/// dropped (Photos, Mail, pictures in a browser).
enum DroppedFiles {
    static let types: [NSPasteboard.PasteboardType] =
        [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    /// Where those apps put what they make. Emptied when bb1 starts.
    static let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("bb1-drops", isDirectory: true)
    private static let queue = OperationQueue()

    private static func paths(_ info: NSDraggingInfo) -> [String] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return (urls ?? []).map(\.path)
    }

    private static func promises(_ info: NSDraggingInfo) -> [NSFilePromiseReceiver] {
        info.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver] ?? []
    }

    /// How many (0: nothing bb1 can send).
    static func count(_ info: NSDraggingInfo) -> Int {
        let n = paths(info).count
        return n > 0 ? n : promises(info).count
    }

    /// Calls `done` (main thread) with the files, once they're all there.
    static func take(_ info: NSDraggingInfo, _ done: @escaping ([String]) -> Void) -> Bool {
        let ready = paths(info)
        if !ready.isEmpty { done(ready); return true }
        let promised = promises(info)
        guard !promised.isEmpty else { return false }
        let to = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)) != nil else { return false }
        let made = Locked<[String]>([])
        let group = DispatchGroup()
        for p in promised {
            // It's called once for every file; how many is known after asking.
            let left = Locked(0)
            group.enter()
            p.receivePromisedFiles(atDestination: to, options: [:], operationQueue: queue) { url, error in
                if let error {
                    Log.info("files: the other app didn't hand over a file: \(error.localizedDescription)")
                } else {
                    made.with { $0.append(url.path) }
                }
                if left.with({ n -> Bool in n -= 1; return n == 0 }) { group.leave() }
            }
            let expected = max(p.fileNames.count, 1)
            if left.with({ n -> Bool in n += expected; return n == 0 }) { group.leave() }
        }
        group.notify(queue: .main) { done(made.get.sorted()) }
        return true
    }
}
