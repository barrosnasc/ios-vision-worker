import Foundation

enum ExecutionPhase: String, Codable, Sendable {
    case idle, metadata, analysis, validating, loading, preparing, inferring, thumbnail
    var title: String {
        switch self {
        case .idle: "Ocioso"
        case .metadata: "Lendo metadados"
        case .analysis: "Executando Wasm"
        case .validating: "Validando modelos"
        case .loading: "Carregando"
        case .preparing: "Preparando imagem"
        case .inferring: "Inferindo"
        case .thumbnail: "Gerando JXL"
        }
    }
}

struct SlotAccess: Codable, Sendable, Equatable {
    enum Disposition: String, Codable, Sendable { case loaded, reused, switched }
    let model: String
    let disposition: Disposition
}

struct ModelObservation: Codable, Sendable {
    var activeModel: String? = nil
    var phase: ExecutionPhase = .idle
    var requestedModel: String? = nil
    var lastSlotAccess: SlotAccess? = nil
    enum CodingKeys: String, CodingKey {
        case activeModel = "active_model", phase, requestedModel = "requested_model", lastSlotAccess = "last_slot_access"
    }
}

/// Only scalar measurements and explicit cache decisions; never vectors/images.
struct InferenceSummary: Codable, Sendable {
    var decodeMS: Double = 0
    var loadMS: Double = 0
    var inferMS: Double = 0
    var cacheEvents: [SlotAccess] = []
}

/// One actual Core ML slot; release it before switching model identities.
protocol ModelCache: Sendable {
    var activeModel: String? { get async }
    var observation: ModelObservation { get async }
    func reportActivity(_ phase: ExecutionPhase, model: String?)
    func releaseActiveModel() async
}

extension ModelCache {
    var observation: ModelObservation { get async { ModelObservation(activeModel: await activeModel) } }
    func reportActivity(_ phase: ExecutionPhase, model: String? = nil) {}
}

actor EmptyModelCache: ModelCache {
    var activeModel: String? { nil }
    func releaseActiveModel() async {}
}

enum ModelBudget {
    // Orçamento para TODO o processo, não uma garantia do sistema operacional.
    static let processMemoryCeilingBytes: UInt64 = 4_500_000_000
}
