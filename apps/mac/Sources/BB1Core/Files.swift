import Foundation
import Network

/// One transfer, for the app to show.
public struct Transfer {
    public enum Phase: Equatable {
        /// Getting ready, or the other computer isn't answering right now.
        case waiting
        case moving
        case done
        case failed(String)
        case cancelled
    }

    public let id: String
    /// "holiday.mov", or "3 files"
    public let name: String
    public let peer: String
    public let incoming: Bool
    public internal(set) var phase: Phase = .waiting
    public internal(set) var done: UInt64 = 0
    public internal(set) var total: UInt64 = 0
    /// Bytes a second, lately.
    public internal(set) var rate = 0.0
    /// Where it was saved (coming in, once done), or what was sent.
    public internal(set) var path: String?

    public var over: Bool { phase != .waiting && phase != .moving }

    public var fraction: Double {
        phase == .done ? 1 : total == 0 ? 0 : min(1, Double(done) / Double(total))
    }

    /// "Sending to Studio", "Saved in Downloads/bb1"
    public var status: String {
        switch phase {
        case .waiting where done > 0: return "Waiting for \(peer)"
        case .waiting, .moving: return incoming ? "Coming from \(peer)" : "Sending to \(peer)"
        case .done:
            guard incoming else { return "Sent to \(peer)" }
            guard let path else { return "Saved" }
            let folder = FileStore.info(path, followLinks: true)?.isFolder == true ? path : (path as NSString).deletingLastPathComponent
            return "Saved in \(FileStore.shortPath(folder))"
        case .failed(let why): return why.hasPrefix("bb1") ? why : why.prefix(1).uppercased() + why.dropFirst()
        case .cancelled: return "Cancelled"
        }
    }

    /// "1.2 of 4.2 GB, 2 min left"
    public var progress: String {
        let all = FileStore.size(total)
        var here = FileStore.size(done)
        // "1.8 of 4.2 GB": the unit once, when it's the same.
        if let unit = here.split(separator: " ").last, all.hasSuffix(" \(unit)") { here = String(here.dropLast(unit.count + 1)) }
        var s = "\(here) of \(all)"
        if phase == .moving, rate > 1000 {
            let left = Double(total > done ? total - done : 0) / rate
            switch left {
            case ..<5: break
            case ..<60: s += ", \(Int(left)) s left"
            case ..<3600: s += ", \(Int((left / 60).rounded(.up))) min left"
            default: s += String(format: ", %.1f h left", left / 3600)
            }
        }
        return s
    }
}

/// A way to reach a computer, and how to sign in there.
public struct FileRoute {
    public let endpoint: NWEndpoint
    public let auth: ControlChannel.ClientAuth
    public init(endpoint: NWEndpoint, auth: ControlChannel.ClientAuth) { self.endpoint = endpoint; self.auth = auth }

    public static func address(_ host: String, _ port: UInt16) -> NWEndpoint {
        .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 47803)
    }
}

/// Who to send to.
public struct FileRecipient {
    /// Its device ID, when it's known.
    public let id: String
    public let name: String
    /// How to reach it, best first. Asked again for every try: it may have moved to another network.
    public let routes: () -> [FileRoute]
    /// It's watching this Mac: tell it there's something for it. False: it isn't any more.
    public let invite: ((FileOffer) -> Bool)?
    public init(id: String, name: String, routes: @escaping () -> [FileRoute], invite: ((FileOffer) -> Bool)? = nil) {
        self.id = id; self.name = name; self.routes = routes; self.invite = invite
    }
}

/// Files between computers, any size, both ways (docs/decisions/0007-file-transfer.md; the Rust app has the
/// same in core/files.rs).
///
/// Every transfer has a connection of its own (purpose "files"), so a stream's messages never wait behind one.
/// A bb1 that's running takes them on port 47803 whether or not it's shared; one that is shared also takes them
/// on its usual port. After sign-in the sender offers, the receiver says where to start, and everything follows
/// in order; when the connection breaks the sender comes back with the same ID and carries on at the exact byte.
///
/// A host can't always connect to the computer watching it (a firewall there), so it asks for it over the stream
/// instead (`fileWaiting`) and that computer comes and gets the files.
///
/// While a stream is running on either side, a transfer only takes what the line has to spare: it watches how
/// long its data is on the way and slows down as soon as that grows.
public final class Files {
    public struct Config: Equatable {
        public var name: String
        public var deviceId: String
        public var folder: String
        /// Take files from the other computers.
        public var receive: Bool
        /// Computers on this Tailscale account may send without having connected before.
        public var allowTailscale: Bool
        public init(name: String, deviceId: String, folder: String, receive: Bool, allowTailscale: Bool) {
            self.name = name; self.deviceId = deviceId; self.folder = folder
            self.receive = receive; self.allowTailscale = allowTailscale
        }
    }

    /// Binary frames, told apart from messages (JSON, which starts with "{") by their first byte.
    /// Contents: 0x01, item index (u32), offset in that item (u64), bytes.
    static let chunk: UInt8 = 0x01
    static let chunkHeader = 13
    /// How much arrived on this connection (u64), and whether a stream is running there (u8).
    static let ack: UInt8 = 0x02

    static let chunkSize = 256 * 1024
    /// While a stream is running: small pieces, so none of them holds up a frame.
    static let gentleChunk = 32 * 1024
    /// Nothing heard for this long: the connection's gone.
    static let silence = 60.0
    /// Keep trying to reach the other computer for this long after the last byte.
    static let giveUp = 3600.0

    private struct Outgoing {
        let paths: [String]
        let to: FileRecipient
    }

    private final class Job {
        var view: Transfer
        /// What was moved when, for the speed.
        var pace: [(at: Date, done: UInt64)] = []
        var cancelled = false
        /// To break off a connection that's in the middle of something.
        var link: FileLink?
        let outgoing: Outgoing?
        /// A connection the other computer opened for this (`fileFetch`), for the thread that sends it.
        var fetched: FileLink?
        let knock = DispatchSemaphore(value: 0)
        /// Coming in: which computer it's from, and which of its connections is the latest.
        let from: String
        var turn = 0
        /// Coming in: one connection at a time writes to the disk.
        let disk = NSLock()
        init(_ view: Transfer, outgoing: Outgoing? = nil, from: String = "") {
            self.view = view; self.outgoing = outgoing; self.from = from
        }
    }

    /// How one connection's worth of a transfer ended.
    private enum Over: Error {
        case done(String?)
        case cancelled
        /// Trying again won't help.
        case failed(String)
        /// The connection broke: try again.
        case lost(String)
    }

    /// What this Mac calls a computer, by the name it announces. Set it before `listen`.
    public var displayName: (String) -> String = { $0 }
    /// Something to show changed (at most ten times a second). Any thread.
    public var onChange: (() -> Void)?
    /// A transfer began (`!over`) or ended. Any thread.
    public var onMilestone: ((Transfer) -> Void)?

    /// Guards everything below, and the jobs' fields.
    private let lock = NSRecursiveLock()
    private var cfg: Config
    private var jobs: [Job] = []
    private var isStreaming = false
    private var told = Date.distantPast
    private var stopped = false
    private var listener: NWListener?
    private var activity: NSObjectProtocol?
    private let queue = DispatchQueue(label: "bb1.files")
    /// Connections that haven't said what they want yet.
    private var arriving: [ControlChannel] = []

    public init(_ cfg: Config) {
        self.cfg = cfg
        if cfg.receive { DispatchQueue.global(qos: .utility).async { FileStore.cleanUp(cfg.folder) } }
    }

    private func locked<R>(_ body: () throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: Listening

    /// Take files on `BB1.filesPort` (`BB1_FILES_PORT` overrides it), and say so on the home network.
    public func listen() {
        queue.async { self.startListening() }
    }

    private func startListening() {
        guard !locked({ stopped }) else { return }
        let port = ProcessInfo.processInfo.environment["BB1_FILES_PORT"].flatMap(UInt16.init) ?? BB1.filesPort
        func again(_ why: String) {
            Log.info("files: can't take files on port \(port) (\(why)); trying again in 30 s")
            queue.asyncAfter(deadline: .now() + 30) { [weak self] in self?.startListening() }
        }
        do {
            let l = try NWListener(using: ControlChannel.tcpParameters(.bestEffort), on: NWEndpoint.Port(rawValue: port)!)
            l.service = service()
            l.stateUpdateHandler = { [weak self, weak l] state in
                switch state {
                case .ready: Log.info("files: taking files on port \(port)")
                case .failed(let error):
                    l?.cancel()
                    self?.listener = nil
                    again(error.localizedDescription)
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] in self?.accept($0) }
            l.start(queue: queue)
            listener = l
        } catch { again(error.localizedDescription) }
    }

    private func service() -> NWListener.Service? {
        let c = config
        return c.receive ? NWListener.Service(name: c.name, type: BB1.filesBonjourType, txtRecord: NWTXTRecord(["id": c.deviceId])) : nil
    }

    /// Before quitting: let go of the network name and break off what's running.
    public func stop() {
        let links = locked { () -> [FileLink] in stopped = true; return jobs.compactMap(\.link) }
        links.forEach { $0.close() }
        queue.async { self.listener?.cancel(); self.listener = nil }
    }

    public func configure(_ new: Config) {
        let old = locked { () -> Config in defer { cfg = new }; return cfg }
        guard old != new else { return }
        queue.async { self.listener?.service = self.service() }
        if new.receive, !old.receive || old.folder != new.folder {
            DispatchQueue.global(qos: .utility).async { FileStore.cleanUp(new.folder) }
        }
    }

    public var config: Config { locked { cfg } }

    /// A stream is running here (either way): transfers keep out of its way.
    public var streaming: Bool {
        get { locked { isStreaming } }
        set { locked { isStreaming = newValue } }
    }

    /// Newest first.
    public var transfers: [Transfer] { locked { jobs.reversed().map(\.view) } }

    private func job(_ id: String) -> Job? { locked { jobs.first { $0.view.id == id } } }

    public func cancel(_ id: String) {
        guard let job = self.job(id), let link = locked({ () -> FileLink?? in
            if job.view.over { return nil }
            job.cancelled = true
            defer { job.link = nil }
            return .some(job.link)
        }) else { return }
        end(job, .cancelled)
        job.knock.signal()
        // The transfer's own thread tells the other side. This is for one that's stuck.
        if job.outgoing != nil {
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) { link?.close() }
        } else {
            Thread.detachNewThread {
                link?.interrupt()
                // With no connection right now, nobody else throws away what arrived.
                job.disk.lock()
                self.throwAway(job)
                job.disk.unlock()
            }
        }
    }

    /// Take a finished one off the list.
    public func clear(_ id: String) {
        locked { jobs.removeAll { $0.view.id == id && $0.view.over } }
        onChange?()
    }

    /// Send one that failed again.
    public func retry(_ id: String) {
        guard let job = self.job(id), let out = job.outgoing, case .failed = locked({ job.view.phase }) else { return }
        clear(id)
        send(out.paths, to: out.to)
    }

    // MARK: Showing how it's going

    private func tell(now: Bool) {
        let due = locked { () -> Bool in
            // A Mac doesn't go to sleep halfway through.
            let busy = jobs.contains { $0.view.phase == .moving }
            if busy, activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Moving files between computers")
            } else if !busy, let a = activity {
                ProcessInfo.processInfo.endActivity(a)
                activity = nil
            }
            guard now || Date().timeIntervalSince(told) >= 0.1 else { return false }
            told = Date()
            return true
        }
        if due { onChange?() }
    }

    private func moved(_ job: Job, _ done: UInt64) {
        let fresh = locked { () -> Bool? in
            if job.view.over { return nil }
            let now = Date()
            if job.pace.last.map({ now.timeIntervalSince($0.at) > 0.05 }) ?? true { job.pace.append((now, done)) }
            while job.pace.count > 2, now.timeIntervalSince(job.pace[0].at) > 3 { job.pace.removeFirst() }
            let first = job.pace[0], secs = now.timeIntervalSince(first.at)
            job.view.done = done
            if secs > 0.2 { job.view.rate = Double(done > first.done ? done - first.done : 0) / secs }
            defer { job.view.phase = .moving }
            return job.view.phase == .waiting
        }
        if let fresh { tell(now: fresh) }
    }

    private func waiting(_ job: Job) {
        locked {
            if job.view.over { return }
            job.pace = []
            job.view.phase = .waiting
            job.view.rate = 0
        }
        tell(now: true)
    }

    private func end(_ job: Job, _ phase: Transfer.Phase, path: String? = nil) {
        guard let t = locked({ () -> Transfer? in
            if job.view.over { return nil }
            if phase == .done { job.view.done = job.view.total }
            job.view.phase = phase
            job.view.rate = 0
            if let path { job.view.path = path }
            job.link = nil
            // Finished ones stay on the list, but not forever.
            var extra = jobs.filter(\.view.over).count - 20
            jobs.removeAll { j in
                guard extra > 0, j.view.over, j !== job else { return false }
                extra -= 1
                return true
            }
            return job.view
        }) else { return }
        Log.info("files: \(t.name) \(t.incoming ? "from" : "to") \(t.peer): \(t.phase)")
        tell(now: true)
        onMilestone?(t)
    }

    // MARK: Sending

    /// Send these files and folders. Returns the transfer's ID.
    @discardableResult
    public func send(_ paths: [String], to: FileRecipient) -> String {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var view = Transfer(id: id, name: FileStore.label(paths), peer: to.name, incoming: false)
        view.path = paths.first
        let job = Job(view, outgoing: Outgoing(paths: paths, to: to))
        locked { jobs.append(job) }
        tell(now: true)
        onMilestone?(view)
        thread("bb1 send") { self.run(job, paths, to) }
        return id
    }

    private func thread(_ name: String, _ body: @escaping () -> Void) {
        let t = Thread(block: body)
        t.name = name
        t.qualityOfService = .utility
        t.start()
    }

    private func isCancelled(_ job: Job) -> Bool { locked { job.cancelled } }

    private func run(_ job: Job, _ paths: [String], _ to: FileRecipient) {
        let items: [FileStore.Item]
        do { items = try FileStore.scan(paths) } catch { return end(job, .failed(why(error))) }
        let offer = locked { () -> FileOffer in
            job.view.total = items.reduce(0) { $0 + $1.item.size }
            return FileOffer(id: job.view.id, name: job.view.name, files: items.filter { $0.item.kind == "file" }.count, bytes: job.view.total)
        }
        Log.info("files: sending \(offer.name) (\(offer.files) files, \(FileStore.size(offer.bytes))) to \(to.name)")
        var wait = 0.5, tries = 0, lastByte = Date(), best: UInt64 = 0
        while true {
            let over: Over
            do { over = push(job, try reach(job, to, offer), offer, items) } catch { over = error as? Over ?? .lost(why(error)) }
            if isCancelled(job) { return end(job, .cancelled) }
            var reason = ""
            switch over {
            case .done: return end(job, .done)
            case .cancelled: return end(job, .cancelled)
            case .failed(let why): return end(job, .failed(why))
            case .lost(let why): reason = why
            }
            let (done, quitting) = locked { (job.view.done, stopped) }
            if quitting { return }
            if done > best { (best, lastByte, tries, wait) = (done, Date(), 0, 0.5) }
            tries += 1
            // Never got anywhere: say so soon. Halfway through: it's worth waiting for.
            if (best == 0 && tries >= 3) || Date().timeIntervalSince(lastByte) > Files.giveUp {
                return end(job, .failed(reason.hasPrefix("couldn't reach") ? reason : "the connection to \(to.name) keeps breaking"))
            }
            Log.info("files: \(offer.name) to \(to.name): \(reason); trying again")
            waiting(job)
            let until = Date() + wait
            while Date() < until, !isCancelled(job) { Thread.sleep(forTimeInterval: 0.1) }
            wait = min(wait * 2, 10)
        }
    }

    private func why(_ error: Error) -> String { (error as? FileProblem)?.why ?? error.localizedDescription }

    /// A connection to the other computer: one it opens, if it's watching this one, else one to it.
    private func reach(_ job: Job, _ to: FileRecipient, _ offer: FileOffer) throws -> FileLink {
        if let invite = to.invite {
            locked { () -> FileLink? in defer { job.fetched = nil }; return job.fetched }?.close()
            if invite(offer) {
                let until = Date() + 8
                while Date() < until, !isCancelled(job) {
                    if let link = locked({ () -> FileLink? in defer { job.fetched = nil }; return job.fetched }) { return link }
                    _ = job.knock.wait(timeout: .now() + 0.3)
                }
            }
        }
        var refused: String?
        for r in to.routes() {
            if isCancelled(job) { throw Over.cancelled }
            do {
                let link = try dial(r, to.name)
                // The address may be another computer's by now.
                if !to.id.isEmpty, !link.peerId.isEmpty, link.peerId != to.id {
                    Log.info("files: \(r.endpoint) is \(link.peerName) now, not \(to.name)")
                    link.close()
                    continue
                }
                return link
            } catch Over.failed(let why) {
                Log.info("files: \(r.endpoint) (\(r.auth.mode)): \(why)")
                refused = why
            } catch Over.lost(let why) {
                Log.info("files: \(r.endpoint) (\(r.auth.mode)): \(why)")
            }
        }
        if let refused { throw Over.failed(refused) }
        throw Over.lost("couldn't reach \(to.name). Is bb1 open there?")
    }

    /// Connects and signs in; blocks. Throws `Over.failed` when it's turned away, `.lost` when nobody answers.
    private func dial(_ r: FileRoute, _ name: String) throws -> FileLink {
        let c = config, q = DispatchQueue(label: "bb1.files.link", qos: .utility)
        let channel = ControlChannel(connection: NWConnection(to: r.endpoint, using: ControlChannel.tcpParameters(.bestEffort)),
                                     role: .client(clientName: c.name, deviceId: c.deviceId, auth: r.auth, askCode: { $0(nil) }), queue: q)
        channel.purpose = "files"
        let done = DispatchSemaphore(value: 0)
        let result = Locked<Result<FileLink, Over>?>(nil)
        func finish(_ r: Result<FileLink, Over>) {
            if result.with({ current in defer { current = current ?? r }; return current == nil }) { done.signal() }
        }
        channel.onAuthenticated = { [unowned channel] _ in finish(.success(FileLink(channel, name: name))) }
        channel.onClose = { reason in
            switch reason {
            case .rejected(let why): finish(.failure(.failed(why)))
            case .closed(let why): finish(.failure(.lost(why)))
            }
        }
        channel.start()
        if done.wait(timeout: .now() + 15) == .timedOut {
            finish(.failure(.lost("it didn't answer")))
            q.async { channel.close(.closed("it didn't answer")) }
        }
        return try result.get!.get()
    }

    /// Sends everything the receiver doesn't have yet over this connection.
    private func push(_ job: Job, _ link: FileLink, _ offer: FileOffer, _ items: [FileStore.Item]) -> Over {
        locked { job.link = link }
        link.send(.fileOffer(offer))
        var start = 0, offset: UInt64 = 0
        do {
            waitForReady: while true {
                switch try link.read(Files.silence).frame {
                case .message(.fileReady(let i, let o)):
                    (start, offset) = (max(0, i), o)
                    break waitForReady
                case .message(let m): if let over = ending(m) { link.close(); return over }
                default: break
                }
            }
        } catch { link.close(); return .lost(why(error)) }
        guard start <= items.count else { link.close(); return .failed("the other computer lost track of it") }
        let before = items[..<start].reduce(offset) { $0 + $1.item.size }
        moved(job, before)

        var flow = Flow(), sent: UInt64 = 0, allSent = false, heard = Date()
        /// Takes in what the other side said meanwhile.
        func listen(_ seconds: Double) throws {
            var wait = seconds
            while let got = try link.next(wait) {
                (wait, heard) = (0, got.at)
                switch got.frame {
                case .ack(let n, let gentle): flow.ack(n, gentle: gentle, at: got.at)
                case .message(let m): if let over = ending(m) { throw over }
                default: break
                }
            }
            if isCancelled(job) { throw Over.cancelled }
            // Quiet is fine while there's nothing on its way.
            if !allSent, sent <= flow.acked { heard = Date() }
            if Date().timeIntervalSince(heard) > Files.silence { throw FileLink.Broken(why: "nothing came back for a minute") }
        }
        func pushAll() throws {
            for i in start..<items.count {
                let it = items[i]
                link.send(.fileItem(it.item))
                guard it.item.kind == "file" else { try listen(0); continue }
                var at = i == start ? min(offset, it.item.size) : 0
                if at == it.item.size { continue }
                let fd = try FileStore.openSource(it, at: at)
                defer { close(fd) }
                while at < it.item.size {
                    // Wait until there's room on the way.
                    try listen(0)
                    flow.gentleHere = streaming
                    while sent - min(sent, flow.acked) >= flow.window() {
                        try listen(0.2)
                        flow.gentleHere = streaming
                    }
                    moved(job, before + flow.acked)
                    let want = Int(min(it.item.size - at, UInt64(flow.gentle ? Files.gentleChunk : Files.chunkSize)))
                    var frame = Data(capacity: Files.chunkHeader + want)
                    frame.append(Files.chunk)
                    frame.appendLE(UInt32(i))
                    frame.appendLE(at)
                    try autoreleasepool { try FileStore.read(fd, want, into: &frame, of: it) }
                    at += UInt64(want)
                    sent += UInt64(want)
                    flow.onWay.append((sent, Date()))
                    try link.sendBinary(frame)
                }
            }
            link.send(.fileEnd)
            allSent = true
            // All sent: the receiver says when it's saved.
            while true {
                try listen(0.2)
                moved(job, before + flow.acked)
            }
        }
        let over: Over
        do { try pushAll(); over = .lost("") } catch {
            over = error as? Over ?? (error is FileLink.Broken ? .lost(why(error)) : .failed(why(error)))
        }
        switch over {
        case .cancelled: link.send(.fileCancel("cancelled")); link.finish()
        case .failed(let why): link.send(.fileCancel(why)); link.finish()
        default: link.close()
        }
        return over
    }

    // MARK: Taking them

    /// May this computer send files here, or come and get some?
    public func authorize(_ request: ControlChannel.AuthRequest, _ reply: @escaping (ControlChannel.AuthDecision) -> Void) {
        let c = config
        let stranger = "\(c.name) doesn't know \(request.deviceName) yet: connect to it with bb1 once"
        func known(_ secret: Data?) {
            if let secret, !secret.isEmpty { reply(.secret(secret)) } else { reply(.reject(stranger)) }
        }
        guard !request.deviceId.isEmpty else { return known(nil) }
        switch request.mode {
        // One that connects here.
        case "device": known(PairedDevice.store.load().first { $0.id == request.deviceId }?.secret)
        // One this Mac connects to.
        case "host": known(KnownHost.store.load().first { $0.hostId == request.deviceId }?.secret)
        case "tailscale":
            guard c.allowTailscale else { return reply(.reject("Tailscale sign-in is turned off on \(c.name)")) }
            DispatchQueue.global().async {
                if let no = Tailscale.whyNot(request.deviceName, at: request.remoteAddress) { reply(.reject(no)) } else { reply(.tailscaleVerified) }
            }
        default: reply(.reject(stranger))
        }
    }

    private func accept(_ conn: NWConnection) {
        let c = config
        weak var ref: ControlChannel?
        // (The old pairing key isn't for this port: nobody has this one.)
        let channel = ControlChannel(connection: conn, role: .host(hostName: c.name, hostId: c.deviceId, legacyKey: .generate(), authorize: { [weak self] request, reply in
            guard let self, ref?.purpose == "files" else { return reply(.reject("this port is only for files")) }
            self.authorize(request, reply)
        }), queue: DispatchQueue(label: "bb1.files.link", qos: .utility))
        ref = channel
        locked { arriving.append(channel) }
        channel.onAuthenticated = { [weak self, weak channel] _ in
            guard let self, let channel else { return }
            self.locked { self.arriving.removeAll { $0 === channel } }
            if channel.purpose == "files" { self.connected(channel) } else { channel.close(.closed("this port is only for files")) }
        }
        channel.onClose = { [weak self, weak channel] reason in
            self?.locked { self?.arriving.removeAll { $0 === channel } }
            if case .rejected(let why) = reason { Log.info("files: turned away \(channel?.peerName ?? ""): \(why)") }
        }
        channel.start()
        channel.queue.asyncAfter(deadline: .now() + 15) { [weak channel] in
            if let channel, channel.keys == nil { channel.close(.closed("handshake timed out")) }
        }
    }

    /// A signed-in "files" connection from another computer. Call it from the channel's `onAuthenticated`.
    public func connected(_ channel: ControlChannel) {
        // The name this Mac gave it, when it did.
        let known = KnownHost.store.load().first { $0.hostId == channel.peerId && !channel.peerId.isEmpty }?.name
        let link = FileLink(channel, name: displayName(known ?? channel.peerName))
        thread("bb1 files") { [self] in
            guard case .message(let first)? = try? link.read(Files.silence).frame else { return link.close() }
            switch first {
            case .fileOffer(let offer):
                if config.receive { receive(link, offer) } else { refuse(link, "\(config.name) isn't taking files (bb1's Settings there)") }
            case .fileFetch(let id):
                guard let job = self.job(id), let out = job.outgoing, out.to.invite != nil, out.to.id == link.peerId else {
                    return refuse(link, "there's nothing waiting any more")
                }
                locked { job.fetched = link }
                job.knock.signal()
            default: link.close()
            }
        }
    }

    /// The computer this one is watching has files for it: connect to it and get them.
    public func fetch(_ offer: FileOffer, from route: FileRoute, name: String) {
        thread("bb1 files") { [self] in
            guard config.receive else { return Log.info("files: not getting \(offer.name): receiving is turned off") }
            do {
                let link = try dial(route, name)
                link.send(.fileFetch(id: offer.id))
                guard case .message(.fileOffer(let o))? = try? link.read(Files.silence).frame, o.id == offer.id else { return link.close() }
                receive(link, o)
            } catch Over.failed(let why), Over.lost(let why) {
                Log.info("files: couldn't get \(offer.name) from \(name): \(why)")
            } catch { Log.info("files: couldn't get \(offer.name) from \(name): \(why(error))") }
        }
    }

    private func refuse(_ link: FileLink, _ why: String) {
        Log.info("files: refused \(link.peerName): \(why)")
        link.send(.fileResult(ok: false, message: why))
        link.finish()
    }

    private func receive(_ link: FileLink, _ offer: FileOffer) {
        var fresh = false, turn = 0, wrong: String?, old: FileLink?, ended: Transfer.Phase?
        let job = locked { () -> Job in
            if let j = jobs.first(where: { $0.view.id == offer.id }) {
                if j.outgoing != nil || j.from != link.peerId { wrong = "that isn't its transfer" }
                if j.view.over { ended = j.view.phase }
                if wrong == nil, ended == nil {
                    // It came back before the old connection was seen to be gone: that one stops now.
                    j.turn += 1
                    old = j.link
                    j.link = nil
                    turn = j.turn
                }
                return j
            }
            var view = Transfer(id: offer.id, name: offer.name, peer: link.peerName, incoming: true)
            view.total = offer.bytes
            let j = Job(view, from: link.peerId)
            j.turn = 1
            (fresh, turn) = (true, 1)
            jobs.append(j)
            return j
        }
        if let wrong { return refuse(link, wrong) }
        // It's over here, but the sender didn't hear how it went.
        switch ended {
        case .done?: link.send(.fileResult(ok: true, message: "")); return link.finish()
        case .cancelled?: link.send(.fileCancel("cancelled")); return link.finish()
        case .failed(let why)?: return refuse(link, why)
        default: break
        }
        old?.close()
        job.disk.lock()
        guard locked({ () -> Bool in
            guard job.turn == turn, !job.view.over else { return false }
            job.link = link
            return true
        }) else {
            job.disk.unlock()
            return link.close()
        }
        if fresh {
            Log.info("files: \(offer.name) (\(offer.files) files, \(FileStore.size(offer.bytes))) coming from \(link.peerName)")
            tell(now: true)
            onMilestone?(locked { job.view })
        }
        let over = pull(job, link, offer)
        job.disk.unlock()
        switch over {
        case .done(let path):
            end(job, .done, path: path)
            link.send(.fileResult(ok: true, message: ""))
            link.finish()
        case .cancelled:
            end(job, .cancelled)
            link.send(.fileCancel("cancelled"))
            link.finish()
        case .failed(let why):
            link.send(.fileResult(ok: false, message: why))
            end(job, .failed(why))
            link.finish()
        case .lost(let why):
            link.close()
            Log.info("files: \(offer.name) from \(link.peerName): \(why); it can carry on")
            if locked({ job.turn == turn }) { waiting(job) }
            // Nobody comes back for it: give the space back.
            DispatchQueue.global().asyncAfter(deadline: .now() + Files.giveUp) { [self] in
                job.disk.lock()
                defer { job.disk.unlock() }
                guard locked({ job.turn == turn && !job.view.over }) else { return }
                throwAway(job)
                end(job, .failed("\(job.view.peer) went away before all of it arrived"))
            }
        }
    }

    /// What arrived of a transfer that won't be finished.
    private func throwAway(_ job: Job) {
        try? Incoming(folder: config.folder, id: job.view.id, bytes: 0).discard()
    }

    private func pull(_ job: Job, _ link: FileLink, _ offer: FileOffer) -> Over {
        let store: Incoming
        do { store = try Incoming(folder: config.folder, id: offer.id, bytes: offer.bytes) } catch { return .failed(why(error)) }
        var done = store.finished + store.offset, arrived: UInt64 = 0
        link.send(.fileReady(index: store.index, offset: store.offset))
        if done > 0 { moved(job, done) }
        while true {
            if isCancelled(job) { store.discard(); return .cancelled }
            do {
                switch try link.read(Files.silence).frame {
                case .chunk(let index, let offset, let data):
                    try autoreleasepool { try store.write(index: index, offset: offset, data) }
                    arrived += UInt64(data.count)
                    done += UInt64(data.count)
                    moved(job, done)
                    var ack = Data([Files.ack])
                    ack.appendLE(arrived)
                    ack.append(streaming ? 1 : 0)
                    try link.sendBinary(ack)
                case .message(.fileItem(let item)): try autoreleasepool { try store.begin(item) }
                case .message(.fileEnd):
                    guard done == offer.bytes else { store.discard(); return .failed("some of it is missing") }
                    return .done(try store.finish())
                case .message(let m):
                    if let over = ending(m) { store.discard(); return over }
                default: break
                }
            } catch {
                if isCancelled(job) { store.discard(); return .cancelled }
                if error is FileLink.Broken { return .lost(why(error)) }
                store.discard()
                return .failed(why(error))
            }
        }
    }

    /// A message that ends a transfer.
    private func ending(_ m: ControlMessage) -> Over? {
        switch m {
        case .fileResult(ok: true, message: _): return .done(nil)
        case .fileResult(ok: false, message: let why): return .failed(why)
        case .fileCancel("cancelled"): return .cancelled
        case .fileCancel(let why): return .failed(why)
        default: return nil
        }
    }

    // MARK: Who's there

    /// Who answers at this Tailscale address: its device ID and name, and whether it takes files. nil: nobody. Blocks.
    /// The port for files first, then the one it's shared on (a firewall may only let that one through).
    public func identify(_ ip: String) -> (id: String, name: String, takesFiles: Bool, port: UInt16)? {
        for port in [BB1.filesPort, BB1.controlPort] {
            let c = config, q = DispatchQueue(label: "bb1.files.ask", qos: .utility)
            let channel = ControlChannel(connection: NWConnection(to: FileRoute.address(ip, port), using: ControlChannel.tcpParameters(.bestEffort)),
                                         role: .client(clientName: c.name, deviceId: c.deviceId, auth: .tailscale, askCode: { $0(nil) }), queue: q)
            channel.purpose = "files"
            let done = DispatchSemaphore(value: 0)
            let found = Locked<(String, String, Bool, UInt16)?>(nil)
            channel.onHello = { hello in
                found.with { $0 = (hello.hostId ?? "", hello.name, hello.features?.contains("files") == true, port) }
                return false
            }
            channel.onClose = { reason in
                if case .rejected(let why) = reason { Log.info("files: \(ip) didn't say whether it takes files: \(why)") }
                done.signal()
            }
            channel.start()
            if done.wait(timeout: .now() + 8) == .timedOut { q.async { channel.close(.closed("it didn't answer")) } }
            if let f = found.get { return f }
        }
        return nil
    }
}

/// How much may be on the way, and how that's going.
struct Flow {
    /// On the way at most. Enough for a gigabit line halfway across the world.
    static let window: UInt64 = 32 * 1024 * 1024
    static let gentleWindow: UInt64 = 64 * 1024
    /// How much longer than usual data may take before a gentle transfer slows down.
    static let gentleDelay = 0.015

    var acked: UInt64 = 0
    /// (sent up to here, when)
    var onWay: [(upTo: UInt64, at: Date)] = []
    var gentleHere = false
    private var gentleThere = false
    private var wasGentle = false
    /// While gentle: the window, the quickest trip lately, and when it was last cut.
    private var room: UInt64 = 0
    private var quickest: (trip: Double, at: Date)?
    private var cut: Date?

    var gentle: Bool { gentleHere || gentleThere }

    mutating func window() -> UInt64 {
        if gentle != wasGentle {
            wasGentle = gentle
            (room, quickest, cut) = (4 * Flow.gentleWindow, nil, nil)
        }
        return gentle ? room : Flow.window
    }

    mutating func ack(_ n: UInt64, gentle there: Bool, at now: Date) {
        let fresh = n > acked ? n - acked : 0
        acked = max(acked, n)
        gentleThere = there
        let passed = onWay.prefix(while: { $0.upTo <= n }).count
        guard passed > 0 else { return }
        let trip = max(0, now.timeIntervalSince(onWay[passed - 1].at))
        onWay.removeFirst(passed)
        guard gentle else { return }
        // The quickest trip is what the line does when it's free. Look again every 20 s: it may have changed.
        if quickest.map({ trip < $0.trip || now.timeIntervalSince($0.at) > 20 }) ?? true { quickest = (trip, now) }
        if trip > quickest!.trip + Flow.gentleDelay {
            if cut.map({ now.timeIntervalSince($0) > trip }) ?? true {
                room = max(room * 6 / 10, Flow.gentleWindow)
                cut = now
            }
        } else {
            // Quick until the first time it was too much, then a little per trip.
            room += cut == nil ? fresh : UInt64(Files.gentleChunk) * fresh / max(room, 1)
            room = min(room, Flow.window)
        }
    }
}

/// A signed-in connection for one transfer, for a thread that waits for what comes. (What's on its way is limited
/// by the sender's window, so frames can queue up here without filling the memory.)
final class FileLink {
    enum Frame {
        case message(ControlMessage)
        case chunk(UInt32, UInt64, Data)
        case ack(UInt64, Bool)
        case other
    }

    struct Broken: LocalizedError {
        let why: String
        var errorDescription: String? { why }
    }

    let channel: ControlChannel
    let peerName: String
    let peerId: String
    private let changed = NSCondition()
    private var inbox: [(frame: Frame, at: Date)] = []
    private var broken: String?
    /// Nobody reads any more.
    private var deaf = false
    private let room = DispatchSemaphore(value: 4)

    /// Call it from `onAuthenticated`, so nothing that comes after is missed.
    init(_ channel: ControlChannel, name: String) {
        self.channel = channel
        peerName = name
        peerId = channel.peerId
        channel.onMessage = { [self] in put(.message($0)) }
        channel.onBinary = { [self] in put(FileLink.parse($0)) }
        channel.onClose = { [self] reason in
            changed.lock()
            switch reason {
            case .closed(let why), .rejected(let why): broken = broken ?? why
            }
            changed.broadcast()
            changed.unlock()
        }
    }

    static func parse(_ d: Data) -> Frame {
        switch d.first {
        case Files.chunk? where d.count > Files.chunkHeader:
            return .chunk(d.readLE(1), d.readLE(5), d.dropFirst(Files.chunkHeader))
        case Files.ack? where d.count >= 10:
            return .ack(d.readLE(1), d[d.startIndex + 9] != 0)
        default: return .other
        }
    }

    private func put(_ f: Frame) {
        changed.lock()
        if !deaf { inbox.append((f, Date())) }
        changed.broadcast()
        changed.unlock()
    }

    /// The next frame, or nil if none came within `seconds`.
    func next(_ seconds: Double) throws -> (frame: Frame, at: Date)? {
        changed.lock()
        defer { changed.unlock() }
        let until = Date() + seconds
        while inbox.isEmpty {
            if let broken { throw Broken(why: broken) }
            if seconds <= 0 || !changed.wait(until: until) { break }
        }
        return inbox.isEmpty ? nil : inbox.removeFirst()
    }

    func read(_ seconds: Double) throws -> (frame: Frame, at: Date) {
        guard let f = try next(seconds) else { throw Broken(why: "nothing came for \(Int(seconds)) s") }
        return f
    }

    func send(_ m: ControlMessage) { channel.send(m) }

    /// Waits while the network is still busy with the last few.
    func sendBinary(_ d: Data) throws {
        changed.lock()
        let broken = self.broken
        changed.unlock()
        if let broken, !pendingFrames { throw Broken(why: broken) }
        guard room.wait(timeout: .now() + Files.silence) == .success else { throw Broken(why: "nothing got through for a minute") }
        channel.sendBinary(d) { [room] in room.signal() }
    }

    /// Something's left to read: it may say why the connection ended.
    private var pendingFrames: Bool {
        changed.lock()
        defer { changed.unlock() }
        return !inbox.isEmpty
    }

    /// Makes a waiting `read` give up.
    func interrupt() {
        changed.lock()
        broken = broken ?? "cancelled"
        inbox = []
        changed.broadcast()
        changed.unlock()
    }

    /// The last word is sent: the other side hangs up when it has read it.
    func finish() {
        changed.lock()
        deaf = true
        inbox = []
        changed.unlock()
        channel.finish()
    }

    func close() { channel.queue.async { self.channel.close(.closed("done")) } }
}
