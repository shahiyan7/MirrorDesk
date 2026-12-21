import XCTest
@testable import MirrorCore

final class CongestionTests: XCTestCase {
    /// 60 fps for `seconds`, each frame delayed by `queue(t)` ms on top of a fixed transit time.
    private func feed(_ meter: inout LagMeter, from start: Double, seconds: Double, clockOffset: Double = 5_000_000,
                      queue: (Double) -> Double) -> [LagMeter.Report] {
        var reports: [LagMeter.Report] = []
        var t = start
        while t < start + seconds {
            let capture = UInt64(t * 1e6)
            let arrival = UInt64(t * 1e6 + clockOffset + 8_000 + queue(t) * 1000)
            if let r = meter.add(capture: capture, arrival: arrival, bytes: 10_000) { reports.append(r) }
            t += 1.0 / 60
        }
        return reports
    }

    func testMeasuresQueueingDelayNotClockOffset() {
        var meter = LagMeter()
        let calm = feed(&meter, from: 0, seconds: 5) { _ in 0 }
        XCTAssertEqual(calm.last!.lag, 0, accuracy: 1)
        XCTAssertEqual(calm.last!.fps, 60, accuracy: 2)
        XCTAssertEqual(calm.last!.mbps, 4.8, accuracy: 0.2)
        // A queue builds up by 100 ms per second.
        let building = feed(&meter, from: 5, seconds: 3) { t in (t - 5) * 100 }
        XCTAssertGreaterThan(building.last!.lag, 150)
    }

    func testControllerStepsDownOnSustainedLagOnly() {
        var c = BitrateController(tier: 1, tiers: 5)
        let ok = LagMeter.Report(lag: 5, worst: 20, fps: 60, mbps: 5)
        let bad = LagMeter.Report(lag: 200, worst: 400, fps: 40, mbps: 15)
        for _ in 0..<3 { XCTAssertEqual(c.update(ok), .keep) }
        XCTAssertEqual(c.update(bad), .keep)       // one bad second is noise
        XCTAssertEqual(c.update(ok), .keep)
        XCTAssertEqual(c.update(bad), .keep)
        XCTAssertEqual(c.update(bad), .down)
        XCTAssertEqual(c.tier, 2)
        // Back up only after a long calm stretch.
        var decisions: [BitrateController.Decision] = []
        for _ in 0..<50 { decisions.append(c.update(ok)) }
        XCTAssertEqual(decisions.filter { $0 == .up }.count, 1)
        XCTAssertEqual(c.tier, 1)
        // That step failed: the next attempt waits twice as long.
        for _ in 0..<3 { _ = c.update(ok) }
        _ = c.update(bad); XCTAssertEqual(c.update(bad), .down)
        decisions = []
        for _ in 0..<60 { decisions.append(c.update(ok)) }
        XCTAssertFalse(decisions.contains(.up))
    }

    func testNeverStepsPastTheEnds() {
        var c = BitrateController(tier: 4, tiers: 5)
        let bad = LagMeter.Report(lag: 500, worst: 900, fps: 20, mbps: 2)
        for _ in 0..<10 { XCTAssertEqual(c.update(bad), .keep) }
    }
}
