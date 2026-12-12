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
    enum Disposition: String, Codable, Sendable { case loaded, reused, switched, evicted }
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
    var activeModels: [String] = []
    var evictionEvents: [SlotAccess] = []
    var phase: ExecutionPhase = .idle
    var requestedModel: String? = nil
    var lastSlotAccess: SlotAccess? = nil
    var coremlVerified: Bool? = nil
    var modelStatus: String? = nil
    var computeUnits: String? = nil
    enum CodingKeys: String, CodingKey {
        case activeModels = "active_models", evictionEvents = "eviction_events"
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

/// Residency is owned by the serial inference queue; lifecycle release clears all residents.
protocol ModelCache: Sendable {
    var activeModel: String? { get async }
    var activeModels: [String] { get async }
    var observation: ModelObservation { get async }
    func reportActivity(_ phase: ExecutionPhase, model: String?)
    func releaseActiveModel() async
    func invalidate(role: String) async
    func modelCatalog() async -> [YOLOModelStatus]
    func ggufProfiles() async -> [GGUFModelProfile]
}

extension ModelCache {
    func invalidate(role: String) async { await releaseActiveModel() }
    func modelCatalog() async -> [YOLOModelStatus] { [] }
    func ggufProfiles() async -> [GGUFModelProfile] { [] }
    var activeModels: [String] { get async { await activeModel.map { [$0] } ?? [] } }
    var observation: ModelObservation { get async {
        ModelObservation(activeModel: await activeModel, activeModels: await activeModels)
    } }
    func reportActivity(_ phase: ExecutionPhase, model: String? = nil) {}
}

actor EmptyModelCache: ModelCache {
    var activeModel: String? { nil }
    func releaseActiveModel() async {}
}

enum ModelBudget {
    // Conservative planning allowances, never disk size interpreted as resident RAM.
    static let cacheMemoryBudgetBytes: UInt64 = 768 * 1_048_576
    static let lightModelAllowanceBytes: UInt64 = 256 * 1_048_576
    static func isLight(_ role: String) -> Bool { ["yolo11n", "vehicle_full", "plate_full3"].contains(role) }
    static func evictions(residents: [String], loading role: String) -> [String] {
        if !isLight(role) { return residents }
        return residents.filter { !isLight($0) || $0 == role }
    }
    // Orçamento para TODO o processo, não uma garantia do sistema operacional.
    static let processMemoryCeilingBytes: UInt64 = 4_500_000_000
}
