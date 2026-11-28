import XCTest
@testable import VisionWorker

final class WorkerTelemetryTests: XCTestCase {
    func testDutyCycleLatencyGapsAndBoundedSeries() {
        var telemetry = WorkerTelemetry()
        XCTAssertNil(telemetry.avgMS)
        telemetry.sample(now: 0, memoryMB: 1000, queueDepth: 0)
        telemetry.setBusy(true, now: 500_000_000)
        telemetry.setBusy(false, now: 1_500_000_000)
        telemetry.recordLatency(10)
        telemetry.recordLatency(30)
        telemetry.sample(now: 2_000_000_000, memoryMB: 900, queueDepth: 2)
        XCTAssertEqual(telemetry.avgMS, 20)
        XCTAssertEqual(telemetry.latencySamples, 2)
        XCTAssertEqual(telemetry.points.first?.usagePercent, 50)
        XCTAssertEqual(telemetry.points.first?.latencyMS, 20)
        XCTAssertEqual(telemetry.points.first?.queueDepth, 2)
        telemetry.sample(now: 2_100_000_000, memoryMB: 800, queueDepth: 1)
        XCTAssertEqual(telemetry.points.count, 1, "Health polling must not fabricate extra buckets")
        telemetry.sample(now: 4_000_000_000, memoryMB: 1000, queueDepth: 0)
        XCTAssertNil(telemetry.points.last?.latencyMS)
        XCTAssertEqual(telemetry.points.last?.usagePercent, 0)
        for second in stride(from: 6, through: 70, by: 2) {
            telemetry.sample(now: UInt64(second) * 1_000_000_000, memoryMB: 1000, queueDepth: 0)
        }
        XCTAssertEqual(telemetry.points.count, 30)
        XCTAssertEqual(telemetry.points.last?.elapsedS, 70)
    }

    func testMeanUsesLast64RealFiniteLatenciesAndSparklinePreservesUnknown() {
        var telemetry = WorkerTelemetry()
        for sample in 1...65 { telemetry.recordLatency(Double(sample)) }
        telemetry.recordLatency(.nan)
        telemetry.recordLatency(-1)
        XCTAssertEqual(telemetry.latencySamples, 64)
        XCTAssertEqual(telemetry.avgMS, 33.5)
        XCTAssertEqual(TelemetrySparkline.render([0, 50, 100, nil], ceiling: 100), "▁▄█·")
        XCTAssertEqual(TelemetrySparkline.render([nil, 0, 10]), "·▁█")
    }
}
