import Foundation

enum ExecutionPhase: String, Codable, Sendable {
    case idle, metadata, analysis, validating, loading, preparing, inferring, postprocessing, thumbnail
    var title: String {
        switch self {
        case .idle: "Ocioso"
        case .metadata: "Lendo metadados"
        case .analysis: "Executando Wasm"
        case .validating: "Validando modelos"
        case .loading: "Carregando"
        case .preparing: "Preparando imagem"
        case .inferring: "Inferindo"
        case .postprocessing: "Filtrando detecções"
        case .thumbnail: "Gerando JXL"
        }
    }
}

struct SlotAccess: Codable, Sendable, Equatable {
    enum Disposition: String, Codable, Sendable { case loaded, reused, switched }
    let model: String
    let disposition: Disposition
    var computeUnits: String? = nil
    var fallbackCPU: Bool = false
}

struct SlotMetrics: Codable, Sendable {
    private(set) var switches = 0
    private(set) var coldLoads = 0
    private(set) var consecutiveSwitches = 0
    private(set) var lastColdLoadMS: Double?
    private var previousModel: String?
    var thrashing: Bool { consecutiveSwitches >= 4 }
    enum CodingKeys: String, CodingKey {
        case switches, coldLoads = "cold_loads", consecutiveSwitches = "consecutive_switches"
        case lastColdLoadMS = "last_cold_load_ms", previousModel = "previous_model"
    }
    mutating func loaded(model: String, milliseconds: Double) {
        coldLoads += 1
        if let previousModel, previousModel != model { switches += 1; consecutiveSwitches += 1 }
        else { consecutiveSwitches = 0 }
        previousModel = model
        lastColdLoadMS = milliseconds
    }
    mutating func reused() { consecutiveSwitches = 0 }
}

struct ModelObservation: Codable, Sendable {
    var slotMetrics = SlotMetrics()
    var activeModel: String? = nil
    var phase: ExecutionPhase = .idle
    var requestedModel: String? = nil
    var lastSlotAccess: SlotAccess? = nil
    var coremlVerified: Bool? = nil
    var modelStatus: String? = nil
    var computeUnits: String? = nil
    enum CodingKeys: String, CodingKey {
        case slotMetrics = "slot_metrics"
        case coremlVerified = "coreml_verified", modelStatus = "model_status", computeUnits = "compute_units"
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
    func modelCatalog() async -> [YOLOModelStatus]
}

extension ModelCache {
    func modelCatalog() async -> [YOLOModelStatus] { [] }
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
