import Foundation

enum WorkerState: String, Codable, Sendable {
    case idle, busy, conserving
}

enum ThermalLevel: String, Codable, Sendable {
    case nominal, fair, serious, critical, unknown

    var requiresConservation: Bool {
        self == .serious || self == .critical || self == .unknown
    }
}

struct ResourceSample: Sendable {
    let thermal: ThermalLevel
    let availableMemoryBytes: UInt64
    var processMemoryBytes: UInt64? = nil

    var availableMemoryMB: Double { Double(availableMemoryBytes) / 1_048_576 }
}

struct WorkerStateMachine: Sendable {
    private(set) var state: WorkerState = .idle
    static let lowMemoryBytes: UInt64 = 512 * 1_048_576
    static let recoveryMemoryBytes: UInt64 = 768 * 1_048_576

    mutating func update(sample: ResourceSample, isExecuting: Bool) {
        // Histerese evita alternância contínua quando a memória oscila.
        let threshold = state == .conserving ? Self.recoveryMemoryBytes : Self.lowMemoryBytes
        if sample.thermal.requiresConservation || sample.availableMemoryBytes < threshold ||
            (sample.processMemoryBytes ?? 0) >= ModelBudget.processMemoryCeilingBytes {
            state = .conserving
        } else {
            state = isExecuting ? .busy : .idle
        }
    }
}
