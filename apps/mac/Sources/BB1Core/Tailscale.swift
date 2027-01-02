import Foundation

/// Reads from the local Tailscale app via its command-line tool. Everything here blocks for up to a
/// few seconds, so call it off the main thread.
public enum Tailscale {
    public struct Peer {
        public let name: String
        public let ip: String
        public let online: Bool
        public let login: String
        public let os: String
        /// Non-nil when Tailscale has a direct path (e.g. "192.168.3.77:48994").
        public let directAddress: String?
        /// The relay region it falls back to (e.g. "jnb").
        public let relay: String?
    }

    public struct Status {
        public let selfLogin: String
        public let selfDisplayName: String
        public let selfPictureURL: URL?
        public let selfName: String
        public let selfIPs: [String]
        public let peers: [Peer]
    }

    private static let candidates = [
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]

    public static var isInstalled: Bool { cli != nil }

    private static var cli: String? { candidates.first { FileManager.default.isExecutableFile(atPath: $0) } }

    private static func run(_ args: [String], timeout: TimeInterval = 4) -> Data? {
        guard let cli else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: cli)
        task.arguments = args
        // Tailscale.app's program is both the app and the command-line tool, and picks by whether it seems
        // to run in a terminal (SHLVL, TERM…). bb1 has none of those, so without this it starts as the app
        // and never answers: on a Mac without Tailscale's CLI installed, nobody could sign in.
        task.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { $1 }
        let out = Pipe()
        task.standardOutput = out
        task.standardError = Pipe()
        do { try task.run() } catch { return nil }
        let data = Locked(Data())
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let d = out.fileHandleForReading.readDataToEndOfFile()
            data.with { $0 = d }
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            task.terminate()
            return nil
        }
        task.waitUntilExit()
        return task.terminationStatus == 0 ? data.get : nil
    }

    public static func status() -> Status? {
        guard let data = run(["status", "--json"]),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let me = root["Self"] as? [String: Any] else { return nil }
        let users = root["User"] as? [String: Any] ?? [:]
        func login(_ node: [String: Any]) -> String {
            let id = (node["UserID"] as? NSNumber)?.stringValue ?? "\(node["UserID"] ?? "")"
            return (users[id] as? [String: Any])?["LoginName"] as? String ?? ""
        }
        let peers = (root["Peer"] as? [String: Any] ?? [:]).values.compactMap { value -> Peer? in
            guard let p = value as? [String: Any], let ips = p["TailscaleIPs"] as? [String], let ip = ips.first else { return nil }
            let cur = p["CurAddr"] as? String ?? ""
            let relay = p["Relay"] as? String ?? ""
            return Peer(name: p["HostName"] as? String ?? ip, ip: ip, online: p["Online"] as? Bool ?? false,
                        login: login(p), os: p["OS"] as? String ?? "",
                        directAddress: cur.isEmpty ? nil : cur, relay: relay.isEmpty ? nil : relay)
        }
        let meID = (me["UserID"] as? NSNumber)?.stringValue ?? "\(me["UserID"] ?? "")"
        let profile = users[meID] as? [String: Any] ?? [:]
        return Status(selfLogin: login(me), selfDisplayName: profile["DisplayName"] as? String ?? login(me),
                      selfPictureURL: (profile["ProfilePicURL"] as? String).flatMap(URL.init(string:)),
                      selfName: me["HostName"] as? String ?? "",
                      selfIPs: me["TailscaleIPs"] as? [String] ?? [], peers: peers)
    }

    /// The Tailscale account that owns the device at this address, if it's on our tailnet.
    public static func whoisLogin(_ ip: String) -> String? {
        guard let data = run(["whois", "--json", ip]),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = root["UserProfile"] as? [String: Any] else { return nil }
        return profile["LoginName"] as? String
    }

    private static let ownLogin = Locked<(login: String, at: Date)?>(nil)

    /// This Mac's own account, remembered for 5 minutes.
    public static func selfLogin() -> String? {
        if let known = ownLogin.get, Date().timeIntervalSince(known.at) < 300 { return known.login }
        guard let login = status()?.selfLogin else { return nil }
        ownLogin.with { $0 = (login, Date()) }
        return login
    }

    /// Is the device at this address on this Mac's own Tailscale account? nil: yes. Else why not.
    public static func whyNot(_ who: String, at address: String?) -> String? {
        guard let address, isTailscaleIP(address) else { return "Tailscale sign-in only works over a Tailscale address" }
        let login = whoisLogin(address), me = selfLogin()
        if let login, let me {
            if login == me {
                Log.info("host: Tailscale says \(who) belongs to \(login): letting it in")
                return nil
            }
            return "\(login) isn't this Mac's Tailscale account (\(me))"
        }
        Log.info("host: Tailscale didn't say \(login == nil ? "whose device \(address) is" : "which account this Mac is on")")
        return "this Mac couldn't check with Tailscale whose device that is"
    }

    /// 100.64.0.0/10 or fd7a:115c:a1e0::/48
    public static func isTailscaleIP(_ address: String) -> Bool {
        let a = address.split(separator: "%").first.map(String.init) ?? address
        if a.lowercased().hasPrefix("fd7a:115c:a1e0:") { return true }
        let parts = a.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    /// Is the device at this address reached directly on the home network (the same house, not across the internet)?
    public static func isAtHome(_ ip: String, in status: Status?) -> Bool {
        status?.peers.first { $0.ip == ip }?.directAddress.map(isPrivateEndpoint) ?? false
    }

    /// "192.168.1.20:41641" or "[fd00::1]:41641": a private (home-network) address?
    public static func isPrivateEndpoint(_ endpoint: String) -> Bool {
        guard let colon = endpoint.lastIndex(of: ":") else { return false }
        let host = endpoint[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        let v4 = host.split(separator: ".").compactMap { UInt8($0) }
        if v4.count == 4 {
            return v4[0] == 10 || (v4[0] == 172 && (16...31).contains(v4[1])) || (v4[0] == 192 && v4[1] == 168)
                || (v4[0] == 169 && v4[1] == 254)
        }
        guard host.contains(":"), let first = UInt16(host.prefix { $0 != ":" }, radix: 16) else { return false }
        return first & 0xfe00 == 0xfc00 || first & 0xffc0 == 0xfe80
    }

    /// "direct", "relayed via jnb", or nil if not a Tailscale peer.
    public static func pathDescription(to ip: String, in status: Status?) -> String? {
        guard let peer = status?.peers.first(where: { $0.ip == ip }) else { return nil }
        if peer.directAddress != nil { return "direct" }
        return "relayed\(peer.relay.map { " via \($0)" } ?? "")"
    }
}
