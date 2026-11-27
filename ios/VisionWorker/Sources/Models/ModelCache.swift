import Foundation

/// Contrato para a próxima fase: a implementação deve liberar o slot antes da troca.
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
