import Foundation

struct UsagePoint: Codable, Sendable {
    var intervalStartS: Double? = nil
    let elapsedS: Double
    let usagePercent: Double
    let latencyMS: Double?
    let availableMemoryMB: Double
    let queueDepth: Int

    enum CodingKeys: String, CodingKey {
        case intervalStartS = "interval_start_s"
        case elapsedS = "elapsed_s", usagePercent = "usage_percent", latencyMS = "latency_ms"
        case availableMemoryMB = "available_memory_mb", queueDepth = "queue_depth"
    }
}

/// Bounded session telemetry, owned by WorkerService. Usage is FIFO occupancy,
/// not CPU utilization. Empty latency buckets stay unknown (never fake zeroes).
struct WorkerTelemetry: Sendable {
    private(set) var points: [UsagePoint] = []
    private var latencies: [Double] = []
    private var bucketLatencies: [Double] = []
    private var origin: UInt64?
    private var bucketStart: UInt64?
    private var transitionAt: UInt64?
    private var busy = false
    private var busyNS: UInt64 = 0

    var avgMS: Double? { latencies.isEmpty ? nil : latencies.reduce(0, +) / Double(latencies.count) }
    var latencySamples: Int { latencies.count }

    mutating func setBusy(_ value: Bool, now: UInt64) {
        initialize(now)
        accumulate(now)
        busy = value
    }

    mutating func recordLatency(_ milliseconds: Double) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        if latencies.count == 64 { latencies.removeFirst() }
        latencies.append(milliseconds)
        bucketLatencies.append(milliseconds)
        // At most 64 samples per bucket, even for very fast clients.
        if bucketLatencies.count > 64 { bucketLatencies.removeFirst() }
    }

    mutating func sample(now: UInt64, memoryMB: Double, queueDepth: Int) {
        initialize(now)
        guard let start = bucketStart, now >= start, now - start >= 2_000_000_000 else { return }
        accumulate(now)
        let duration = Double(now - start)
        let latency = bucketLatencies.isEmpty ? nil : bucketLatencies.reduce(0, +) / Double(bucketLatencies.count)
        if points.count == 30 { points.removeFirst() }
        points.append(UsagePoint(intervalStartS: Double(start - (origin ?? start)) / 1_000_000_000, elapsedS: Double(now - (origin ?? now)) / 1_000_000_000,
                                 usagePercent: min(100, Double(busyNS) / duration * 100),
                                 latencyMS: latency, availableMemoryMB: memoryMB, queueDepth: queueDepth))
        bucketStart = now
        busyNS = 0
        bucketLatencies.removeAll(keepingCapacity: true)
    }

    private mutating func initialize(_ now: UInt64) {
        if origin == nil { origin = now; bucketStart = now; transitionAt = now }
    }

    private mutating func accumulate(_ now: UInt64) {
        if let previous = transitionAt, now >= previous, busy { busyNS += now - previous }
        transitionAt = now
    }
}

enum TelemetrySparkline {
    static func render(_ values: [Double?], ceiling: Double? = nil) -> String {
        guard !values.isEmpty else { return "·" }
        let levels = Array("▁▂▃▄▅▆▇█")
        let scale = max(ceiling ?? values.compactMap { $0 }.max() ?? 0, 0.001)
        return String(values.suffix(30).map { value in
            guard let value, value.isFinite, value >= 0 else { return Character("·") }
            if value == 0 { return Character("▁") }
            return levels[max(1, min(7, Int(min(1, value / scale) * 7)))]
        })
    }
}
