import BB1Core
import CryptoKit
import Foundation
import Network

// Quick checks for the protocol pieces that don't need a screen or a network.
// Run with: swift run bb1-selftest
// `swift run bb1-selftest --vectors <file>` writes fixed test vectors that other clients
// (apps/windows) check themselves against: protocol/vectors.json.

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--vectors" {
    try writeVectors(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    exit(0)
}

var failures = 0
func check(_ name: String, _ condition: @autoclosure () throws -> Bool) {
    do {
        if try condition() { print("PASS  \(name)") } else { print("FAIL  \(name)"); failures += 1 }
    } catch {
        print("FAIL  \(name): \(error)"); failures += 1
    }
}

// Pairing key text round trip
let key = PairingKey.generate()
check("pairing key round trip", PairingKey(string: key.display) == key)
check("pairing key ignores case and dashes", PairingKey(string: key.display.lowercased().replacingOccurrences(of: "-", with: "")) == key)
check("pairing key rejects garbage", PairingKey(string: "hello") == nil)
check("pairing key format", key.display.count == 29)

// Handshake: both sides derive the same keys, wrong key fails
let cn = Handshake.randomNonce(), hn = Handshake.randomNonce()
let proof = Handshake.proof(key, side: "client", clientNonce: cn, hostNonce: hn)
check("proof verifies", Handshake.verify(key, side: "client", clientNonce: cn, hostNonce: hn, proof: proof))
check("proof is side-bound", !Handshake.verify(key, side: "host", clientNonce: cn, hostNonce: hn, proof: proof))
check("wrong key rejected", !Handshake.verify(PairingKey.generate(), side: "client", clientNonce: cn, hostNonce: hn, proof: proof))

let keysA = Handshake.sessionKeys(key, clientNonce: cn, hostNonce: hn)
let keysB = Handshake.sessionKeys(key, clientNonce: cn, hostNonce: hn)
let sealer = StreamSealer(key: keysA.clientToHost)
let opener = StreamSealer(key: keysB.clientToHost)
check("stream seal/open", try opener.open(try sealer.seal(Data("one".utf8))) == Data("one".utf8)
      && opener.open(try sealer.seal(Data("two".utf8))) == Data("two".utf8))
check("stream rejects replay", (try? opener.open(try StreamSealer(key: keysA.clientToHost).seal(Data("one".utf8)))) == nil)

// Frame payload encode/decode
let payload = FramePayload(codec: .hevc, parameterSets: [Data([1, 2, 3]), Data([4, 5])], sampleData: Data(repeating: 9, count: 5000))
let decoded = FramePayload.decode(payload.encode())
check("payload round trip", decoded?.codec == .hevc && decoded?.parameterSets == payload.parameterSets && decoded?.sampleData == payload.sampleData)

// Seal a frame, packetize, shuffle, reassemble, open
let big = Data((0..<250_000).map { UInt8($0 & 0xFF) })
let aad = VideoPacketHeader.aad(flags: VideoPacketHeader.keyframeFlag, epoch: 3, frameId: 42, captureUs: 123_456)
let sealed = try FrameCrypto.seal(big, key: keysA.video, frameId: 42, aad: aad)
var packets = Packetizer.packets(sealed: sealed, flags: VideoPacketHeader.keyframeFlag, epoch: 3, frameId: 42, captureUs: 123_456)
check("packets fit in a datagram", packets.allSatisfy { $0.count <= BB1.maxDatagram })
packets.shuffle()
let r = Reassembler()
var frame: Reassembler.Frame?
for p in packets { if let f = r.add(p, nowUs: 1) { frame = f } }
check("reassembled frame", frame != nil && frame!.isKeyframe && frame!.epoch == 3)
check("frame opens", try FrameCrypto.open(frame!.sealed, key: keysB.video, frameId: 42, aad: frame!.aad) == big)
check("tampered metadata rejected", (try? FrameCrypto.open(frame!.sealed, key: keysB.video, frameId: 42,
                                                          aad: VideoPacketHeader.aad(flags: 0, epoch: 3, frameId: 42, captureUs: 123_456))) == nil)

// A lost packet is asked for again; the frame completes when the resent packet arrives, even after a newer frame
let r2 = Reassembler()
let p1 = Packetizer.packets(sealed: sealed, flags: 0, epoch: 1, frameId: 1, captureUs: 0)
let p2 = Packetizer.packets(sealed: sealed, flags: 0, epoch: 1, frameId: 2, captureUs: 0)
let p4 = Packetizer.packets(sealed: sealed, flags: 0, epoch: 1, frameId: 4, captureUs: 0)
var got: [UInt32] = []
for p in p1.dropLast() { if let f = r2.add(p, nowUs: 0) { got.append(f.frameId) } }
for p in p2 { if let f = r2.add(p, nowUs: 1_000) { got.append(f.frameId) } }
let asks = r2.requests(nowUs: 10_000, quietUs: 3_000, retryUs: 8_000, maxTries: 4)
check("asks for exactly the missing packet", asks.count == 1 && asks[0].frameId == 1 && asks[0].indices == [UInt16(p1.count - 1)])
check("doesn't ask again too soon", r2.requests(nowUs: 12_000, quietUs: 3_000, retryUs: 8_000, maxTries: 4).isEmpty)
if let f = r2.add(p1.last!, nowUs: 13_000) { got.append(f.frameId); check("resent frame is marked", f.wasRetransmitted) }
check("frame completes after resend", got == [2, 1])
for p in p4 { _ = r2.add(p, nowUs: 20_000) }
let whole = r2.requests(nowUs: 30_000, quietUs: 3_000, retryUs: 8_000, maxTries: 4)
check("a frame never seen is asked for whole", whole.contains { $0.frameId == 3 && $0.indices == nil })
r2.floor = 4
check("nothing asked below the floor", r2.requests(nowUs: 60_000, quietUs: 3_000, retryUs: 8_000, maxTries: 4).isEmpty)

// Far away: a big keyframe may take seconds to trickle in, and packets arrive unevenly
let r3 = Reassembler()
let slow = Packetizer.packets(sealed: sealed, flags: VideoPacketHeader.keyframeFlag, epoch: 1, frameId: 7, captureUs: 0)
var slowDone = false, knownToArrive = true
for (i, p) in slow.enumerated() {
    let now = UInt64(i) * 20_000
    r3.expire(nowUs: now, maxAgeUs: 1_300_000)
    if i > 0, r3.arrivingKeyframe(nowUs: now, withinUs: 700_000) != 7 { knownToArrive = false }
    if r3.add(p, nowUs: now) != nil { slowDone = true }
}
check("a keyframe that takes \(slow.count / 50) s is kept until it's whole", slowDone && knownToArrive)
_ = r3.add(Packetizer.packets(sealed: sealed, flags: VideoPacketHeader.keyframeFlag, epoch: 1, frameId: 9, captureUs: 0)[0], nowUs: 10_000_000)
check("one that stopped coming isn't waited for", r3.arrivingKeyframe(nowUs: 11_000_000, withinUs: 700_000) == nil
      && r3.expire(nowUs: 12_000_000, maxAgeUs: 1_300_000) == 1)
check("resends wait longer far away", Reassembler.patienceUs(rttUs: 8_000) == 3_000 && Reassembler.patienceUs(rttUs: 300_000) == 37_500)
let r4 = Reassembler()
func tiny(_ id: UInt32) -> Data { Packetizer.packets(sealed: Data([1]), flags: 0, epoch: 1, frameId: id, captureUs: 0)[0] }
_ = r4.add(tiny(1), nowUs: 0); _ = r4.add(tiny(3), nowUs: 1_000)
check("a frame that was overtaken isn't asked for", r4.requests(nowUs: 11_000, quietUs: 37_500, retryUs: 450_000, maxTries: 4).isEmpty
      && r4.add(tiny(2), nowUs: 12_000)?.wasRetransmitted == false)

let r5 = Reassembler()
var askedFor: [UInt16] = []
for (i, p) in slow.prefix(100).enumerated() { // 8 ms apart, like a big frame on a slow line
    let now = UInt64(i) * 8_000
    if i != 5 && i != 50 { _ = r5.add(p, nowUs: now) }
    askedFor += r5.requests(nowUs: now + 4_000, quietUs: 3_000, retryUs: 15_000_000, maxTries: 4).flatMap { $0.indices ?? [] }
}
check("only what's lost is asked for while the rest is still coming", askedFor == [5, 50])
check("the rest once it stops", r5.requests(nowUs: 900_000, quietUs: 3_000, retryUs: 15_000_000, maxTries: 4).first?.indices?.first == 100
      && r5.requests(nowUs: 950_000, quietUs: 3_000, retryUs: 15_000_000, maxTries: 4).isEmpty)

// The bitrate follows the line
var noisy = LineRate(), cuts = 0
for i in 0..<120 {
    let packets = UInt64(3000 * noisy.rate), before = noisy.rate
    noisy.step(packets: packets, resent: packets * UInt64(5 + i % 5) / 100, backingUp: false, lowest: 0.15)
    if i >= 20 && noisy.rate < before { cuts += 1 }
}
check("steady noise isn't taken for congestion", cuts <= 2 && noisy.rate >= 0.8)
check("a 4K screen can go down to 3 Mbps", abs(LineRate.lowest(fullMbps: 80) * 80 - 3) < 0.001 && LineRate.lowest(fullMbps: 20) == 0.15)
var slowLine = LineRate(rate: 15 / 80)
for _ in 0..<20 { // carries 4 Mbps
    let sent = 80 * slowLine.rate, packets = sent * 104
    slowLine.step(packets: UInt64(packets), resent: UInt64(packets * max(0, (sent - 4) / sent)), backingUp: false, lowest: LineRate.lowest(fullMbps: 80))
}
check("it gets down to what a slow line carries", slowLine.rate * 80 < 8)
var moved = LineRate(rate: 0.5), atHome = LineRate(), farAway = LineRate()
for full in [30.0, 80] { moved.resize(fullMbps: full, isFar: true); atHome.resize(fullMbps: full, isFar: false); farAway.resize(fullMbps: full, isFar: true) }
check("another screen size keeps what the line carries", abs(moved.rate * 80 - 15) < 0.001 && atHome.rate == 1 && abs(farAway.rate * 80 - 30) < 0.001)
var delay = LineDelay(), firstCut: Int?
for i in 0..<20 where delay.note(ms: i < 10 ? 300 : 700, nowUs: UInt64(i + 1) * 250_000) != nil && firstCut == nil { firstCut = i }
check("a line that backs up for a second is noticed", firstCut == 13 && delay.normalMs == 300)
var spiky = LineDelay()
check("a spike isn't", !(0..<40).contains { spiky.note(ms: $0 % 8 == 7 ? 900 : 300, nowUs: UInt64($0 + 1) * 250_000) != nil })
check("home-network endpoints", Tailscale.isPrivateEndpoint("192.168.1.20:41641") && Tailscale.isPrivateEndpoint("[fd00::1]:41641")
      && !Tailscale.isPrivateEndpoint("100.64.0.1:41641") && !Tailscale.isPrivateEndpoint("203.0.113.9:41641") && !Tailscale.isPrivateEndpoint("[2001:db8::1]:41641"))

// UDP hello
let hello = UDPHello.make(sessionId: 77, key: keysA.video)
check("udp hello parses", UDPHello.parse(hello) == 77 && UDPHello.verify(hello, key: keysB.video))
check("udp hello wrong key", !UDPHello.verify(hello, key: Handshake.sessionKeys(PairingKey.generate(), clientNonce: cn, hostNonce: hn).video))

// Control messages survive JSON
let msgs: [ControlMessage] = [.key(KeyMsg(code: 55, down: true, isRepeat: false)), .releaseAll,
                              .scroll(ScrollMsg(dx: 1.5, dy: -3, precise: true, phase: 4, momentum: 0))]
let roundTrip = try msgs.map { try JSONDecoder().decode(ControlMessage.self, from: JSONEncoder().encode($0)) }
check("control messages round trip", roundTrip.count == 3)

// The client's microphone
let voice = Data((0..<MicFormat.bytesPerPacket).map { UInt8($0 & 0xFF) })
let micPacket = MicPacket.make(seq: 7, captureUs: 5, pcm: voice, key: keysA.mic)!
check("mic packet round trip", MicPacket.open(micPacket, key: keysB.mic).map { $0.0 == 7 && $0.1 == voice } == true)
check("mic packet fits in a datagram", micPacket.count <= BB1.maxDatagram)
check("mic has its own key", MicPacket.open(micPacket, key: keysB.video) == nil)
check("mic packet rejects tampering", MicPacket.open(Data(micPacket.dropLast()) + [micPacket.last! ^ 1], key: keysB.mic) == nil)
let micOn = try JSONDecoder().decode(ControlMessage.self, from: JSONEncoder().encode(ControlMessage.mic(MicMsg(state: "ready"))))
check("mic message round trip", { if case .mic(let m) = micOn { return m.state == "ready" && m.detail == nil }; return false }())

// Leaving apps out of the shared sound
let discordOnly = Set(SoundApps.mutedByDefault)
check("muted app is left out", SoundApps.isMuted("com.hnc.Discord", muted: discordOnly))
check("its helpers are left out too", SoundApps.isMuted("com.hnc.Discord.helper.Renderer", muted: discordOnly))
check("other apps keep their sound", !SoundApps.isMuted("com.google.Chrome", muted: discordOnly)
      && !SoundApps.isMuted("com.hnc.DiscordPTB", muted: discordOnly) && !SoundApps.isMuted("com.apple.Music", muted: discordOnly))
check("Chrome's helper counts as Chrome", SoundApps.isMuted("com.google.Chrome.helper", muted: ["com.google.Chrome"]))
check("any Helium bundle id counts", SoundApps.isMuted("net.imput.helium.beta", muted: ["net.imput.helium"])
      && SoundApps.isMuted("net.imput.heliumhelper", muted: ["net.imput.helium"]))

try checkFiles()

print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) failed.")
exit(failures == 0 ? 0 : 1)

// MARK: - Files

/// Passes connections on to `port`, and breaks each of the first `breaks` after `after` bytes.
final class BadLine {
    private let queue = DispatchQueue(label: "bad line")
    private let listener: NWListener
    private var made = 0
    private var open: [NWConnection] = []
    var connections: Int { queue.sync { made } }
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(to port: UInt16, breaks: Int, after limit: Int) throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [unowned self] a in
            made += 1
            let bad = made <= breaks
            let b = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            open += [a, b]
            var left = limit
            func pass(_ from: NWConnection, _ to: NWConnection) {
                from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, over, error in
                    left -= data?.count ?? 0
                    if (bad && left < 0) || error != nil { a.cancel(); b.cancel(); return }
                    to.send(content: data, contentContext: over ? .finalMessage : .defaultMessage, isComplete: over, completion: .contentProcessed { _ in
                        if !over { pass(from, to) }
                    })
                }
            }
            a.start(queue: queue)
            b.start(queue: queue)
            pass(a, b)
            pass(b, a)
        }
        listener.start(queue: queue)
        ready.wait()
    }
}

/// Sends files between two copies of the engine on this Mac, over real connections (apps/windows/tests/files.rs
/// does the same on the other side).
func checkFiles() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("bb1-selftest-\(getpid())").path
    let port: UInt16 = 47913
    // Its own pairings, not this Mac's.
    setenv("BB1_SUPPORT_DIR", root + "/support", 1)
    setenv("BB1_FILES_PORT", "\(port)", 1)
    defer { try? fm.removeItem(atPath: root) }
    let secret = Data(repeating: 7, count: 32)
    PairedDevice.store.save([PairedDevice(id: DeviceIdentity.id, name: "Me", secret: secret, pairedAt: Date(), lastSeen: nil, via: "code")])

    let saved = root + "/saved", source = root + "/source"
    try fm.createDirectory(atPath: source + "/Trip/more/nothing in here", withIntermediateDirectories: true)
    var x: UInt64 = 1
    func file(_ name: String, _ size: Int) throws -> String {
        var d = Data(count: size)
        d.withUnsafeMutableBytes { raw in
            for i in stride(from: 0, to: raw.count, by: 1) {
                x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                raw[i] = UInt8(truncatingIfNeeded: x >> 33)
            }
        }
        try d.write(to: URL(fileURLWithPath: source + "/" + name))
        return source + "/" + name
    }
    func config(_ name: String, _ folder: String) -> Files.Config {
        Files.Config(name: name, deviceId: DeviceIdentity.id, folder: folder, receive: true, allowTailscale: false)
    }
    let there = Files(config("Kenobi", saved)), here = Files(config("Me", root + "/mine"))
    there.listen()
    Thread.sleep(forTimeInterval: 0.5)
    func to(_ port: UInt16, _ secret: Data) -> FileRecipient {
        FileRecipient(id: DeviceIdentity.id, name: "Kenobi", routes: { [FileRoute(endpoint: FileRoute.address("127.0.0.1", port), auth: .device(secret: secret))] })
    }
    func wait(_ f: Files, _ id: String) -> Transfer? {
        let start = Date()
        while Date().timeIntervalSince(start) < 60 {
            if let t = f.transfers.first(where: { $0.id == id }), t.over { return t }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return f.transfers.first { $0.id == id }
    }
    func same(_ a: String, _ b: String) -> Bool { fm.contents(atPath: a) != nil && fm.contents(atPath: a) == fm.contents(atPath: b) }
    /// The hidden folder goes away once nothing's coming in any more.
    func clean() -> Bool {
        for _ in 0..<100 where fm.fileExists(atPath: saved + "/.bb1-incoming") { Thread.sleep(forTimeInterval: 0.02) }
        return !fm.fileExists(atPath: saved + "/.bb1-incoming")
    }

    let film = try file("film.mov", 20_000_000), empty = try file("empty.txt", 0)
    _ = try file("Trip/one.jpg", 300_001)
    _ = try file("Trip/more/two.jpg", 17)
    try fm.createSymbolicLink(atPath: source + "/Trip/first.jpg", withDestinationPath: "one.jpg")
    try fm.createSymbolicLink(atPath: source + "/Trip/outside", withDestinationPath: "../../support")
    let mixed = wait(here, here.send([film, source + "/Trip", empty], to: to(port, secret)))
    check("files: several at once arrive", mixed?.phase == .done && mixed?.name == "3 items" && mixed?.status == "Sent to Kenobi")
    check("files: with the same contents", same(film, saved + "/film.mov") && same(source + "/Trip/more/two.jpg", saved + "/Trip/more/two.jpg")
          && same(empty, saved + "/empty.txt") && fm.fileExists(atPath: saved + "/Trip/more/nothing in here"))
    check("files: links stay inside", (try? fm.destinationOfSymbolicLink(atPath: saved + "/Trip/first.jpg")) == "one.jpg"
          && (try? fm.destinationOfSymbolicLink(atPath: saved + "/Trip/outside")) == nil)
    let when = { (p: String) in (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date ?? .distantPast }
    check("files: keep their dates", abs(when(film).timeIntervalSince(when(saved + "/film.mov"))) < 0.01)
    check("files: nothing left over", clean())

    let line = try BadLine(to: port, breaks: 3, after: 5_000_000)
    let broken = wait(here, here.send([film], to: to(line.port, secret)))
    // Starting over each time would never get past 5 MB.
    check("files: carry on when the line breaks", broken?.phase == .done && line.connections == 4)
    check("files: don't replace one of the same name", same(film, saved + "/film (2).mov") && same(film, saved + "/film.mov"))

    here.streaming = true
    let slow = here.send([film], to: to(port, secret))
    while here.transfers.first(where: { $0.id == slow })?.done == 0 { Thread.sleep(forTimeInterval: 0.002) }
    here.cancel(slow)
    here.streaming = false
    check("files: cancelling one leaves nothing", wait(here, slow)?.phase == .cancelled && clean() && !fm.fileExists(atPath: saved + "/film (3).mov"))

    let wrong = wait(here, here.send([empty], to: to(port, Data(repeating: 1, count: 32))))
    check("files: a wrong secret doesn't get in", { if case .failed? = wrong?.phase { return true }; return false }())
    let nobody = wait(here, here.send([empty], to: to(1, secret)))
    check("files: nobody there", nobody?.status == "Couldn't reach Kenobi. Is bb1 open there?")

    // The computer that's being watched asks the one watching to come and get it.
    let invited = there.send([film], to: FileRecipient(id: DeviceIdentity.id, name: "Viewer", routes: { [] }, invite: { offer in
        here.fetch(offer, from: FileRoute(endpoint: FileRoute.address("127.0.0.1", port), auth: .device(secret: secret)), name: "Kenobi")
        return true
    }))
    check("files: fetched by the one watching", wait(there, invited)?.phase == .done && wait(here, invited)?.phase == .done
          && same(film, root + "/mine/film.mov"))
    there.configure({ var c = there.config; c.receive = false; return c }())
    let refused = wait(here, here.send([empty], to: to(port, secret)))
    check("files: turned off means off", refused?.status.contains("isn't taking files") == true)
    here.stop()
    there.stop()
}

// MARK: - Test vectors for other clients

/// Hello messages have no public initialisers; build them the way they arrive.
func fromJSON<T: Decodable>(_ object: [String: Any]) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
}

func writeVectors(to url: URL) throws {
    func bytes(_ n: Int, _ seed: UInt8) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: Int(seed) &+ $0 &* 7) }) }
    func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    let clientPriv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes(32, 1))
    let hostPriv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes(32, 2))
    let clientNonce = bytes(32, 3), hostNonce = bytes(32, 4), secret = bytes(32, 5)
    let clientPub = clientPriv.publicKey.rawRepresentation, hostPub = hostPriv.publicKey.rawRepresentation
    let shared = try clientPriv.sharedSecretFromKeyAgreement(with: hostPriv.publicKey)
    let transcript = HandshakeV4.transcript(clientNonce: clientNonce, hostNonce: hostNonce, clientPub: clientPub,
                                            hostPub: hostPub, deviceId: "DEVICE-1", hostId: "HOST-1", mode: "device")
    let keys = HandshakeV4.sessionKeys(shared: shared, secret: secret, transcript: transcript)
    let tsKeys = HandshakeV4.sessionKeys(shared: shared, secret: Data(), transcript: transcript)
    func raw(_ k: SymmetricKey) -> Data { k.withUnsafeBytes { Data($0) } }
    let sealer = StreamSealer(key: keys.clientToHost)
    let sealed0 = try sealer.seal(Data("first".utf8)), sealed1 = try sealer.seal(Data("second".utf8))
    let aad = VideoPacketHeader.aad(flags: 3, epoch: 7, frameId: 1234, captureUs: 987_654_321)
    let frame = try FrameCrypto.seal(bytes(3000, 9), key: keys.video, frameId: 1234, aad: aad)
    let packets = Packetizer.packets(sealed: frame, flags: 3, epoch: 7, frameId: 1234, captureUs: 987_654_321)
    let audio = AudioPacket.make(seq: 99, captureUs: 555, pcm: bytes(AudioFormat.bytesPerPacket, 11), key: keys.video)!
    let payload = FramePayload(codec: .h264, parameterSets: [Data([0x67, 1, 2]), Data([0x68, 3])],
                               sampleData: Data([0, 0, 0, 2, 0x65, 0x88])).encode()

    let messages: [ControlMessage] = [
        .clientHello(try fromJSON(["version": 4, "nonce": clientNonce.base64EncodedString(), "name": "PC",
                                   "deviceId": "DEVICE-1", "mode": "tailscale", "ecdhPub": clientPub.base64EncodedString(),
                                   "appBuild": 3, "codecs": ["h264"]])),
        .hostHello(try fromJSON(["version": 4, "nonce": hostNonce.base64EncodedString(), "proof": Data([1, 2]).base64EncodedString(),
                                 "name": "kenobi", "hostId": "HOST-1", "ecdhPub": hostPub.base64EncodedString(), "appBuild": 80])),
        .clientProof(Data([9, 8, 7])),
        .authFailed("nope"),
        .welcome(hostName: "kenobi"),
        .streamConfig(StreamConfig(width: 1920, height: 1080, codec: .h264, fps: 60, bitrateMbps: 30,
                                   lowLatencyEncoder: true, udpPort: 47801, sessionId: 5, epoch: 2)),
        .requestKeyframe(reason: "lost"),
        .ping(PingMsg(seq: 1, clientUs: 2, received: 3, decoded: 4, displayed: 5)),
        .ping(PingMsg(seq: 2, clientUs: 3, received: 4, decoded: 5, displayed: 6, rttMs: 14.5)),
        .pong(PongMsg(seq: 1, clientUs: 2, hostUs: 3, captured: 4, encoded: 5, sent: 6, encodeAvgUs: 7, hostRecoveries: 8)),
        .key(KeyMsg(code: 55, down: true, isRepeat: false)),
        .mouseMove(MouseMoveMsg(x: 0.25, y: 0.75)),
        .mouseButton(MouseButtonMsg(button: 1, down: true, clicks: 2, x: 0.5, y: 0.125)),
        .scroll(ScrollMsg(dx: 1.5, dy: -2.5, precise: false, phase: 0, momentum: 0)),
        .releaseAll,
        .setCursorInVideo(false),
        .notice("hello"),
        .bye("done"),
        .nack(NackMsg(frameId: 9, indices: [1, 2])),
        .nack(NackMsg(frameId: 10, indices: nil)),
        .clientLog("line"),
        .clipboard(ClipboardMsg(text: "copied", png: nil)),
        .clipboard(ClipboardMsg(text: nil, png: Data([0x89, 0x50]))),
        .setAudio(true),
        .paired(PairedMsg(hostId: "HOST-1", hostName: "kenobi", secret: secret)),
        .cursor(CursorMsg(png: Data([1]), width: 16.5, height: 24.5, hotX: 4.5, hotY: 2.5)),
        .capsLock(true),
        .displays(DisplaysMsg(displays: [DisplayInfo(id: "1", name: "Built-in", width: 3024, height: 1964, primary: true),
                                         DisplayInfo(id: "2", name: "LG", width: 3440, height: 1440, primary: false)], current: "2")),
        .selectDisplay(id: "1"),
        .gamepad(GamepadMsg(pad: 0, connected: true, buttons: 0x1010, lt: 255, rt: 0, lx: -32768, ly: 32767, rx: 12, ry: -40,
                            name: "DualSense Wireless Controller")),
        .gamepad(GamepadMsg(pad: 1, connected: false, buttons: 0, lt: 0, rt: 0, lx: 0, ly: 0, rx: 0, ry: 0, name: nil)),
        .rumble(RumbleMsg(pad: 0, large: 200, small: 30)),
        .fileOffer(FileOffer(id: "0a1b2c", name: "Holiday", files: 1, bytes: 5_000_000_000)),
        .fileReady(index: 1, offset: 4_294_967_296),
        .fileItem(FileItem(index: 0, path: "Holiday", kind: "folder", modified: 1_766_000_000_123)),
        .fileItem(FileItem(index: 1, path: "Holiday/beach.mov", kind: "file", size: 5_000_000_000, modified: 1_766_000_000_123, executable: true)),
        .fileItem(FileItem(index: 2, path: "Holiday/best.mov", kind: "link", target: "beach.mov")),
        .fileEnd,
        .fileResult(ok: false, message: "the disk is full"),
        .fileCancel("cancelled"),
        .fileWaiting(FileOffer(id: "0a1b2c", name: "a.txt", files: 1, bytes: 3)),
        .fileFetch(id: "0a1b2c"),
    ]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let json = try messages.map { String(decoding: try encoder.encode($0), as: UTF8.self) }

    let vectors: [String: Any] = [
        "comment": "Written by `swift run bb1-selftest --vectors protocol/vectors.json`. Byte values are hex.",
        "clientPriv": hex(bytes(32, 1)), "hostPriv": hex(bytes(32, 2)),
        "clientPub": hex(clientPub), "hostPub": hex(hostPub),
        "shared": hex(shared.withUnsafeBytes { Data($0) }),
        "clientNonce": hex(clientNonce), "hostNonce": hex(hostNonce), "secret": hex(secret),
        "deviceId": "DEVICE-1", "hostId": "HOST-1", "mode": "device",
        "transcript": hex(transcript),
        "clientProof": hex(HandshakeV4.proof(secret: secret, side: "client", transcript: transcript)),
        "hostProof": hex(HandshakeV4.proof(secret: secret, side: "host", transcript: transcript)),
        "c2h": hex(raw(keys.clientToHost)), "h2c": hex(raw(keys.hostToClient)), "video": hex(raw(keys.video)),
        "tailscaleVideo": hex(raw(tsKeys.video)),
        "sealed0": hex(sealed0), "sealed1": hex(sealed1),
        "framePlain": hex(bytes(3000, 9)), "frameAad": hex(aad), "frameSealed": hex(frame),
        "framePackets": packets.map(hex),
        "audioPcm": hex(bytes(AudioFormat.bytesPerPacket, 11)), "audioPacket": hex(audio),
        "udpHello": hex(UDPHello.make(sessionId: 5, key: keys.video)),
        "payload": hex(payload),
        "messages": json,
    ]
    let data = try JSONSerialization.data(withJSONObject: vectors, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: url)
    print("wrote \(url.path)")
}
