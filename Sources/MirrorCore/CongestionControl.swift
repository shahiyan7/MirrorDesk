import Foundation

/// Watches a live video stream for congestion, the way real-time video stacks (WebRTC's GCC,
/// BBR) do: by queueing delay, not packet loss. TCP never loses frames, it only queues them, so
/// a link that can't keep up shows as frames arriving later and later relative to when the
/// phone captured them.
///
/// The phone's clock and ours differ by an unknown offset, so `arrival - capture` is only
/// meaningful relative to its minimum: that minimum is the empty-queue transit time and
/// anything above it is time spent waiting in a buffer. The minimum is taken over a sliding
/// window so slow clock drift (tens of ppm) can't accumulate.
public struct LagMeter: Sendable {
    public struct Report: Sendable, Equatable {
        /// Median queueing delay over the last second, in milliseconds.
        public var lag: Double
        /// Worst queueing delay over the last second.
        public var worst: Double
        public var fps: Double
        public var mbps: Double
    }

    private var bucketMins: [Double] = []      // one per `bucketSeconds`, newest last
    private var bucketStart: Double?
    private var window: [(at: Double, delay: Double, bytes: Int)] = []
    private var lastReport: Double?
    private let bucketSeconds = 10.0
    private let buckets = 6

    public init() {}

    /// `capture` is the phone's timestamp and `arrival` ours, both in microseconds.
    /// Returns a report once a second.
    public mutating func add(capture: UInt64, arrival: UInt64, bytes: Int) -> Report? {
        let at = Double(arrival) / 1e6
        let delay = (Double(arrival) - Double(capture)) / 1000 // ms, plus an unknown constant

        if bucketStart == nil || at - bucketStart! >= bucketSeconds {
            bucketStart = at
            bucketMins.append(delay)
            if bucketMins.count > buckets { bucketMins.removeFirst() }
        } else {
            bucketMins[bucketMins.count - 1] = min(bucketMins[bucketMins.count - 1], delay)
        }
        window.append((at, delay, bytes))
        window.removeAll { at - $0.at > 1 }

        guard let last = lastReport else { lastReport = at; return nil }
        guard at - last >= 1 else { return nil }
        lastReport = at
        let base = bucketMins.min()!
        let lags = window.map { $0.delay - base }.sorted()
        return Report(lag: lags[lags.count / 2], worst: lags.last!, fps: Double(window.count),
                      mbps: Double(window.reduce(0) { $0 + $1.bytes }) * 8 / 1e6)
    }
}

/// Quality steps for a wireless phone, best first.
public struct StreamTier: Equatable, Sendable {
    public var bitRate: Int
    public var maxSize: Int
    public var maxFPS: Int

    public static let wireless: [StreamTier] = [
        StreamTier(bitRate: 8_000_000, maxSize: 1920, maxFPS: 60),
        StreamTier(bitRate: 5_000_000, maxSize: 1600, maxFPS: 60),
        StreamTier(bitRate: 3_000_000, maxSize: 1280, maxFPS: 60),
        StreamTier(bitRate: 2_000_000, maxSize: 1024, maxFPS: 45),
        StreamTier(bitRate: 1_200_000, maxSize: 800, maxFPS: 30),
    ]
}

/// Decides when to step quality down (fast: lag is what people notice) and back up (slow,
/// and only after a long calm stretch, because each change restarts the encoder).
public struct BitrateController: Sendable {
    public enum Decision: Equatable, Sendable { case keep, down, up }

    public var tier: Int
    public let tiers: Int
    private var congested = 0      // consecutive congested reports
    private var calm = 0           // consecutive calm reports
    private var reports = 0        // since the last change
    /// Raised each time a step up had to be undone, so a link that can't hold a tier
    /// isn't retried every minute.
    private var upPatience: Int
    private var lastWasUp = false

    public static let congestedLag = 120.0, congestedWorst = 300.0, calmWorst = 50.0

    public init(tier: Int, tiers: Int) {
        self.tier = min(max(tier, 0), tiers - 1); self.tiers = tiers
        upPatience = 45
    }

    public mutating func update(_ report: LagMeter.Report) -> Decision {
        reports += 1
        guard reports > 2 else { return .keep } // the start of a stream is always bursty

        // Two bad seconds in a row: a persistent queue, not one late frame.
        if report.lag > Self.congestedLag || report.worst > Self.congestedWorst { congested += 1 } else { congested = 0 }
        calm = report.worst < Self.calmWorst ? calm + 1 : 0

        if congested >= 2 && tier < tiers - 1 {
            if lastWasUp && reports < 60 { upPatience = min(upPatience * 2, 600) } // that step up failed
            tier += 1; congested = 0; calm = 0; reports = 0; lastWasUp = false
            return .down
        }
        if calm >= upPatience && tier > 0 {
            tier -= 1; congested = 0; calm = 0; reports = 0; lastWasUp = true
            return .up
        }
        return .keep
    }
}
