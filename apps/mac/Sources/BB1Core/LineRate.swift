import Foundation

/// How much of full quality a viewer's connection carries right now, from the packets it has to ask for again.
/// Starts from the Windows host's rules (`rate_step` in apps/windows/src/core/host.rs).
public struct LineRate {
    /// Share of the full bitrate (up to 1).
    public var rate: Double
    public var cleanSeconds = 0
    /// This connection's usual share of packets lost (a slow average): noise that doesn't go away at a lower
    /// bitrate. Only loss well above it means we're sending too much.
    public private(set) var usualLoss = 0.0
    private var lossSeconds = 0
    /// The rate that was too much last time: climb slowly around it instead of running into it every few seconds.
    private var ceiling: Double?
    private var lastPackets: UInt64 = 0
    /// The full bitrate `rate` is a share of.
    private var fullMbps: Double?

    public init(rate: Double = 1) { self.rate = rate }

    /// Another screen size has another full bitrate, but the line still carries the same: 12% of a 4K screen's is 33% of
    /// a smaller one's. At full quality on a connection that isn't far away, it stays at full quality.
    public mutating func resize(fullMbps full: Double, isFar: Bool) {
        defer { fullMbps = full }
        guard let old = fullMbps, old != full, full > 0, rate < 1 || isFar else { return }
        rate = min(1, rate * old / full)
        ceiling = ceiling.map { $0 * old / full }
    }

    /// As low as the bitrate goes: 15%, but never more than 3 Mbps. (15% of a 4K screen's 80 Mbps is 12 Mbps,
    /// more than many lines across the world carry, and there was nowhere further down to go.)
    public static func lowest(fullMbps: Double) -> Double { min(0.15, 3 / max(fullMbps, 1)) }

    /// The share of a second's packets lost that means "too much": half again the usual loss plus 3 points,
    /// and never under 5%.
    public static func lossThreshold(usual: Double) -> Double { max(0.05, usual * 1.5 + 0.03) }

    /// One second: the packets sent and the ones asked for again. Back off fast, climb back while nothing extra
    /// is lost. `mayClimb`: false when too little was sent to show the line carries more.
    /// `settled`: false just after a cut, when the losses are still from before it. Returns the loss.
    @discardableResult
    public mutating func step(packets: UInt64, resent: UInt64, backingUp: Bool, lowest: Double,
                              mayClimb: Bool = true, settled: Bool = true) -> Double {
        // Far away, what's asked for again was often sent the second before.
        let of = max(packets, lastPackets)
        lastPackets = packets
        let loss = of > 0 ? Double(resent) / Double(of) : 0
        let tooMuch = resent >= 12 && loss >= LineRate.lossThreshold(usual: usualLoss)
        if tooMuch {
            if settled { cut(to: loss > 0.3 ? 0.5 : 0.7, lowest: lowest) }
            cleanSeconds = 0
        } else {
            cleanSeconds = backingUp ? 0 : cleanSeconds + 1
            if cleanSeconds >= 2 && rate < 1 && mayClimb {
                let near = ceiling.map { rate * 1.25 > $0 && rate < $0 * 1.3 } ?? false
                rate = min(1, rate * (near ? 1.04 : 1.25))
            }
        }
        // Learn the usual loss (over ~20 s) from seconds with enough packets to tell, leaving out the ones that
        // were too much, so congestion can't teach it to ignore congestion.
        if packets >= 100 && !tooMuch {
            lossSeconds += 1
            usualLoss += (min(loss, 0.12) - usualLoss) / Double(min(lossSeconds + 4, 20))
        }
        return loss
    }

    /// Send less: this share of what it was.
    public mutating func cut(to share: Double, lowest: Double) {
        ceiling = rate
        rate = max(lowest, rate * share)
        cleanSeconds = 0
    }
}

/// A viewer's round trips, four a second. When they stay well above this connection's normal (the lowest in the
/// last 30 s) its line is queuing up: the bitrate has to come down before frames arrive late and the picture
/// freezes. Loss only shows up once the queue is full. Like the Windows host's `note_rtt`.
public struct LineDelay {
    private var samples: [(us: UInt64, ms: Double)] = []
    private var high = 0
    private var lastCutUs: UInt64 = 0

    public init() {}

    /// The round trip without any queue. nil: not measured yet (older clients don't say).
    public var normalMs: Double? { samples.map(\.ms).min() }

    /// Measured a few times, so one slow answer doesn't decide.
    public var isKnown: Bool { samples.count >= 4 }

    /// Cut less than 3 s ago: too early to climb back.
    public func backingUp(nowUs: UInt64) -> Bool { lastCutUs > 0 && nowUs &- lastCutUs < 3_000_000 }

    /// Non-nil: the line has been backing up for a full second (a short spike is just Wi-Fi), so send less.
    /// `severe`: a lot less.
    public mutating func note(ms: Double, nowUs: UInt64) -> (severe: Bool, normalMs: Double)? {
        samples.append((nowUs, ms))
        samples.removeAll { nowUs &- $0.us > 30_000_000 }
        let normal = normalMs ?? ms
        let threshold = max(50, min(normal, 150))
        high = ms - normal > threshold ? high + 1 : 0
        guard high >= 4, lastCutUs == 0 || nowUs &- lastCutUs >= 1_000_000 else { return nil }
        lastCutUs = nowUs
        return (ms - normal > threshold * 4, normal)
    }
}
