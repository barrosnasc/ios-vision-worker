import Foundation

/// One actual Core ML slot; release it before switching model identities.
protocol ModelCache: Sendable {
    var activeModel: String? { get async }
    func releaseActiveModel() async
}

actor EmptyModelCache: ModelCache {
    var activeModel: String? { nil }
    func releaseActiveModel() async {}
}

enum ModelBudget {
    // Orçamento para TODO o processo, não uma garantia do sistema operacional.
    static let processMemoryCeilingBytes: UInt64 = 4_500_000_000
}
