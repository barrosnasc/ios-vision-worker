import Foundation
import CryptoKit
@_spi(Fuzzing) import WasmKit

enum OLEDPage: String, CaseIterable, Hashable, Sendable {
    case overview, queue, accesses, metadata, usage, network

    var title: String {
        switch self {
        case .overview: "Resumo"
        case .queue: "Fila"
        case .accesses: "Acessos"
        case .metadata: "Dados"
        case .usage: "Uso"
        case .network: "Rede"
        }
    }
}

struct OLEDUIInput: Codable, Sendable {
    struct ActiveJob: Codable, Sendable {
        let jobID: String
        let state: String
        enum CodingKeys: String, CodingKey { case jobID = "job_id", state }
    }

    struct Job: Codable, Sendable {
        let jobID: String
        let state: String
        let queueWaitMS: Double
        let queueOrder: Int
        var request: JobRequestSummary? = nil
        enum CodingKeys: String, CodingKey {
            case jobID = "job_id", state, request, queueWaitMS = "queue_wait_ms", queueOrder = "queue_order"
        }
    }

    struct Access: Codable, Sendable {
        let jobID: String
        let inputBytes: Int
        let width: Int?
        let height: Int?
        let state: String
        let result: String
        let wasmModules: [String]
        let wasmStatus: String?
        let durationMS: Double
        let request: JobRequestSummary?
        var image: ImageMetadata?
        var analysis: MetadataAnalysis?
        let executedModels: [String]
        var queueWaitMS: Double? = nil
        var decodeMS: Double? = nil
        var loadMS: Double? = nil
        var inferMS: Double? = nil
        var cacheEvents: [SlotAccess]? = nil
        var profile: String? = nil
        var thumbnailMS: Double? = nil
        var thumbnailBytes: Int? = nil
        enum CodingKeys: String, CodingKey {
            case queueWaitMS = "queue_wait_ms", decodeMS = "decode_ms", loadMS = "load_ms", inferMS = "infer_ms"
            case thumbnailMS = "thumbnail_ms", thumbnailBytes = "thumbnail_bytes"
            case cacheEvents = "cache_events", profile
            case jobID = "job_id", inputBytes = "input_bytes", width, height, state, result, request, image, analysis
            case wasmModules = "wasm_modules", wasmStatus = "wasm_status", durationMS = "duration_ms", executedModels = "executed_models"
        }

        init(_ trace: JobAccessTrace) {
            jobID = trace.jobID; inputBytes = trace.inputBytes; width = trace.width; height = trace.height
            state = trace.state.rawValue; result = trace.result; wasmModules = trace.wasmModules
            wasmStatus = trace.wasmStatus; durationMS = trace.durationMS
            request = trace.request; image = trace.image; analysis = trace.analysis; executedModels = trace.executedModels
            queueWaitMS = trace.queueWaitMS; decodeMS = trace.decodeMS; loadMS = trace.loadMS; inferMS = trace.inferMS
            cacheEvents = trace.cacheEvents; profile = trace.profile
            thumbnailMS = trace.thumbnailMS; thumbnailBytes = trace.thumbnailBytes
        }
    }

    let activeModel: String?
    let state: String
    let ipv4: String
    let port: UInt16
    let thermalState: String
    let availableMemoryMB: Double
    let queueDepth: Int
    let activeJob: ActiveJob?
    let jobs: [Job]
    let completedJobs: Int
    let failedJobs: Int
    let estimatedMS: Double?
    let confidence: String?
    let listenerState: String
    let endpoint: String
    let interface: String
    let ipConfiguration: String
    let portConfiguration: String
    let sleepMode: Bool
    let appVersion: String
    let serverMessage: String
    let uiPage: String
    let accessPage: Int
    let avgMS: Double?
    let latencySamples: Int
    let usageSeries: [UsagePoint]

    var modelObservation: ModelObservation = ModelObservation()
    var thumbnailsGenerated: Int = 0
    var yoloModels: [YOLOModelStatus] = []
    var cancellationRequests: Int = 0
    var cancelledJobs: Int = 0
    var rejectedJobs: Int = 0
    var estimateProfile: String? = nil
    var latestAccess: Access? = nil
    var hudSource: String = "nativo"
    var hudHash: String = "—"
    var hudReason: String = ""

    enum CodingKeys: String, CodingKey {
        case yoloModels = "yolo_models", cancellationRequests = "cancellation_requests"
        case thumbnailsGenerated = "thumbnails_generated"
        case modelObservation = "model_observation", cancelledJobs = "cancelled_jobs", rejectedJobs = "rejected_jobs"
        case estimateProfile = "estimate_profile", latestAccess = "latest_access"
        case hudSource = "hud_source", hudHash = "hud_hash", hudReason = "hud_reason"
        case avgMS = "avg_ms", latencySamples = "latency_samples", usageSeries = "usage_series"
        case activeModel = "active_model"
        case state, ipv4, port, jobs, confidence, endpoint, interface, recentAccesses = "recent_accesses"
        case thermalState = "thermal_state", availableMemoryMB = "available_memory_mb"
        case queueDepth = "queue_depth", activeJob = "active_job", completedJobs = "completed_jobs"
        case failedJobs = "failed_jobs", estimatedMS = "estimated_ms"
        case listenerState = "listener_state", ipConfiguration = "ip_configuration"
        case portConfiguration = "port_configuration"
        case sleepMode = "sleep_mode"
        case appVersion = "app_version", serverMessage = "server_message"
        case uiPage = "ui_page", accessPage = "access_page"
    }

    init(snapshot: WorkerSnapshot, ipv4: String, port: UInt16, listenerState: String, sleepMode: Bool = false,
         appVersion: String = "—", serverMessage: String = "—", page: OLEDPage = .overview, accessPage: Int = 0,
         accessWindow: [JobAccessTrace]? = nil, diagnostics: HUDDiagnostics = HUDDiagnostics()) {
        yoloModels = snapshot.yoloModels
        cancellationRequests = snapshot.cancellationRequests
        thumbnailsGenerated = snapshot.thumbnailsGenerated
        modelObservation = snapshot.modelObservation
        cancelledJobs = snapshot.cancelledJobs; rejectedJobs = snapshot.rejectedJobs
        estimateProfile = snapshot.estimateProfile
        latestAccess = snapshot.recentAccesses.last.map(Access.init)
        hudSource = diagnostics.source; hudHash = diagnostics.hash; hudReason = diagnostics.reason
        activeModel = snapshot.activeModel
        state = snapshot.state.rawValue
        self.ipv4 = ipv4
        self.port = port
        thermalState = snapshot.thermalState.rawValue
        availableMemoryMB = snapshot.availableMemoryMB
        queueDepth = snapshot.queueDepth
        let active = snapshot.jobs.first { $0.state == .running || $0.state == .cancelling }
        activeJob = active.map { ActiveJob(jobID: String($0.jobID.uuidString.prefix(8)), state: $0.state.rawValue) }
        jobs = snapshot.jobs.prefix(3).map {
            Job(jobID: String($0.jobID.uuidString.prefix(8)), state: $0.state.rawValue,
                queueWaitMS: $0.queueWaitMS, queueOrder: $0.queueOrder, request: $0.request)
        }
        completedJobs = snapshot.completedJobs
        failedJobs = snapshot.failedJobs
        estimatedMS = snapshot.estimatedMS
        confidence = snapshot.confidence
        avgMS = snapshot.avgMS
        latencySamples = snapshot.latencySamples
        usageSeries = Array(snapshot.usageSeries.suffix(30))
        self.listenerState = listenerState
        endpoint = "\(ipv4):\(port)"
        interface = "IPv4 local (Wi-Fi/Ethernet)"
        ipConfiguration = "Auto detectada pela interface en*"
        portConfiguration = "Info.plist WorkerPort; padrão 8085"
        self.sleepMode = sleepMode
        self.appVersion = appVersion
        self.serverMessage = serverMessage
        uiPage = page.rawValue
        let accesses = accessWindow ?? snapshot.recentAccesses
        self.accessPage = min(max(0, accessPage), max(0, (min(accesses.count, 8) - 1) / (page == .metadata ? 1 : 4)))
        recentAccesses = accesses.suffix(8).map(Access.init)
    }

    var recentAccesses: [Access]

    /// Retain eight compact summaries and selected details within the ABI budget.
    /// Native presentation continues to receive the complete input.
    func boundedData() -> Data? {
        var compact = self
        let selected = max(0, recentAccesses.count - 1 - accessPage * (uiPage == "metadata" ? 1 : 4))
        if let data = try? JSONEncoder().encode(compact), data.count <= OLEDUIRenderer.maximumInputBytes { return data }
        for index in compact.recentAccesses.indices where index != selected {
            compact.recentAccesses[index].image = nil
            compact.recentAccesses[index].analysis = nil
        }
        guard let data = try? JSONEncoder().encode(compact), data.count <= OLEDUIRenderer.maximumInputBytes else { return nil }
        return data
    }
}

enum OLEDRowTone: String, Codable, Sendable { case normal, accent, warning, muted }

/// Semantic fonts preserve Dynamic Type. The Wasm layout owns the selection;
/// the host validates and maps it to platform fonts without arbitrary font sizes.
struct OLEDFontSpec: Codable, Sendable, Equatable {
    enum TextStyle: String, Codable, Sendable {
        case largeTitle = "large_title", title, title2, title3, headline, subheadline, body, callout, footnote, caption, caption2
    }
    enum Design: String, Codable, Sendable { case standard = "default", monospaced, rounded, serif }
    enum Weight: String, Codable, Sendable { case light, regular, medium, semibold, bold }
    let textStyle: TextStyle
    let design: Design
    let weight: Weight
    let tracking: Double

    enum CodingKeys: String, CodingKey { case textStyle = "text_style", design, weight, tracking }
    init(textStyle: TextStyle, design: Design = .standard, weight: Weight = .regular, tracking: Double = 0) {
        self.textStyle = textStyle; self.design = design; self.weight = weight; self.tracking = tracking
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        textStyle = try values.decodeIfPresent(TextStyle.self, forKey: .textStyle) ?? .body
        design = try values.decodeIfPresent(Design.self, forKey: .design) ?? .standard
        weight = try values.decodeIfPresent(Weight.self, forKey: .weight) ?? .regular
        tracking = try values.decodeIfPresent(Double.self, forKey: .tracking) ?? 0
    }
    var isValid: Bool { tracking.isFinite && (-1...6).contains(tracking) }
}

struct OLEDTypography: Codable, Sendable {
    var title: OLEDFontSpec? = nil
    var pageTitle: OLEDFontSpec? = nil
    var sectionTitle: OLEDFontSpec? = nil
    enum CodingKeys: String, CodingKey { case title, pageTitle = "page_title", sectionTitle = "section_title" }
    var isValid: Bool { [title, pageTitle, sectionTitle].compactMap { $0 }.allSatisfy(\.isValid) }
}

struct OLEDRow: Codable, Sendable {
    let label: String
    let value: String
    let tone: OLEDRowTone
}

struct OLEDLayout: Codable, Sendable {
    var hudVersion: Int? = nil
    var typography: OLEDTypography? = nil
    let title: String?
    let subtitle: String?
    let rows: [OLEDRow]
    let sections: [OLEDSection]?
    let showCancelButton: Bool

    enum CodingKeys: String, CodingKey { case title, subtitle, rows, sections, typography; case hudVersion = "hud_version"; case showCancelButton = "show_cancel_button" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hudVersion = try container.decodeIfPresent(Int.self, forKey: .hudVersion)
        typography = try container.decodeIfPresent(OLEDTypography.self, forKey: .typography)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        rows = try container.decodeIfPresent([OLEDRow].self, forKey: .rows) ?? []
        sections = try container.decodeIfPresent([OLEDSection].self, forKey: .sections)
        showCancelButton = try container.decodeIfPresent(Bool.self, forKey: .showCancelButton) ?? false
    }

    init(title: String?, subtitle: String? = nil, sections: [OLEDSection]) {
        self.title = title; self.subtitle = subtitle; self.sections = sections; rows = []; showCancelButton = true; hudVersion = 2
    }

    static func decode(_ data: Data) -> OLEDLayout? {
        guard data.count <= OLEDUIRenderer.maximumOutputBytes,
              let layout = try? JSONDecoder().decode(OLEDLayout.self, from: data),
              layout.typography?.isValid ?? true,
              layout.rows.count + (layout.sections?.reduce(0) { $0 + $1.rows.count } ?? 0) <= OLEDUIRenderer.maximumRows,
              (layout.sections?.count ?? 0) <= OLEDUIRenderer.maximumSections,
              (layout.title?.count ?? 0) <= OLEDUIRenderer.maximumTextLength,
              (layout.subtitle?.count ?? 0) <= OLEDUIRenderer.maximumTextLength,
              (layout.rows + (layout.sections?.flatMap(\.rows) ?? [])).allSatisfy({
                  $0.label.count <= OLEDUIRenderer.maximumTextLength && $0.value.count <= OLEDUIRenderer.maximumTextLength
              }),
              (layout.sections ?? []).allSatisfy({ $0.title.count <= OLEDUIRenderer.maximumTextLength }),
              !layout.rows.isEmpty || !(layout.sections?.isEmpty ?? true) || layout.title != nil || layout.subtitle != nil
        else { return nil }
        return layout
    }
}

struct OLEDSection: Codable, Sendable {
    let title: String
    let rows: [OLEDRow]
}

struct HUDDiagnostics: Sendable {
    var source: String = "nativo"
    var hash: String = "—"
    var reason: String = ""
    var version: Int? = nil
    var description: String { reason.isEmpty ? "Wasm / HUD \(version.map(String.init) ?? "legado")" : "Nativo / \(reason)" }
}
struct HUDRenderResult: Sendable {
    let layout: OLEDLayout?
    let diagnostics: HUDDiagnostics
}
private enum HUDRenderError: Error { case invalidABI, invalidOutput }

actor OLEDUIRenderer {
    static let maximumModuleBytes = 256 * 1024
    static let maximumInputBytes = 16 * 1024
    static let maximumOutputBytes = 8 * 1024
    static let maximumRows = 8
    static let maximumSections = 4
    static let maximumTextLength = 80
    private let moduleURL: URL
    private let bundledModule: URL?
    private let registry: WasmModuleRegistry?

    init(moduleURL: URL = URL.documentsDirectory.appending(path: "ui.wasm"),
         bundledModule: URL? = Bundle.main.url(forResource: "ui", withExtension: "wasm"),
         registry: WasmModuleRegistry? = nil) {
        self.moduleURL = moduleURL
        self.bundledModule = bundledModule
        self.registry = registry
    }

    /// ABI: alloc(i32 size) -> i32; render_ui(i32 input_ptr, i32 input_len) -> i64.
    /// The i64 packs output_ptr in its high 32 bits and output_len in its low 32 bits.
    /// Both input and output are UTF-8 JSON in the module's exported `memory`.
    func render(_ input: OLEDUIInput) async -> OLEDLayout? { await renderDetailed(input).layout }

    func renderDetailed(_ original: OLEDUIInput) async -> HUDRenderResult {
        let dynamic = await registry?.dynamicData(id: "ui")
        let local = FileManager.default.fileExists(atPath: moduleURL.path)
        let url = local ? moduleURL : bundledModule
        guard dynamic != nil || url != nil else {
            return HUDRenderResult(layout: nil, diagnostics: HUDDiagnostics(reason: "ui.wasm ausente"))
        }
        var diagnostics = HUDDiagnostics(source: dynamic != nil ? "modules/ui" : (local ? "Documents/ui.wasm" : "bundle/ui.wasm"))
        guard let moduleData = dynamic ?? url.flatMap(Self.readBoundedModule), moduleData.count <= Self.maximumModuleBytes else {
            diagnostics.reason = "módulo ilegível / acima de 256 KiB"
            return HUDRenderResult(layout: nil, diagnostics: diagnostics)
        }
        diagnostics.hash = SHA256.hash(data: moduleData).map { String(format: "%02x", $0) }.joined()
        var input = original
        input.hudSource = diagnostics.source; input.hudHash = diagnostics.hash; input.hudReason = ""
        guard let inputData = input.boundedData() else {
            diagnostics.reason = "snapshot acima de 16 KiB"
            return HUDRenderResult(layout: nil, diagnostics: diagnostics)
        }
        guard let module = try? parseWasm(bytes: Array(moduleData)) else {
            diagnostics.reason = "Wasm inválido"
            return HUDRenderResult(layout: nil, diagnostics: diagnostics)
        }
        do {
            let store = Store(engine: Engine())
            store.resourceLimiter = OLEDMemoryLimits()
            let instance = try module.instantiate(store: store)
            guard let memory = instance.exports[memory: "memory"],
                  let alloc = instance.exports[function: "alloc"],
                  alloc.type.parameters == [.i32], alloc.type.results == [.i32],
                  let render = instance.exports[function: "render_ui"],
                  render.type.parameters == [.i32, .i32], render.type.results == [.i64],
                  let inputLength = UInt32(exactly: inputData.count),
                  case .i32(let inputPointer)? = try alloc([.i32(inputLength)]).first
            else { throw HUDRenderError.invalidABI }
            let inputStart = Int(inputPointer)
            guard inputStart <= memory.data.count, inputData.count <= memory.data.count - inputStart else { throw HUDRenderError.invalidABI }
            memory.withUnsafeMutableBufferPointer(offset: UInt(inputStart), count: inputData.count) { buffer in
                inputData.withUnsafeBytes { source in buffer.copyMemory(from: source) }
            }
            guard case .i64(let packed)? = try render([.i32(inputPointer), .i32(inputLength)]).first else {
                throw HUDRenderError.invalidABI
            }
            let outputPointer = Int(UInt32(truncatingIfNeeded: packed >> 32))
            let outputLength = Int(UInt32(truncatingIfNeeded: packed))
            let finalMemory = memory.data
            guard outputLength > 0, outputLength <= Self.maximumOutputBytes,
                  outputPointer <= finalMemory.count, outputLength <= finalMemory.count - outputPointer
            else { throw HUDRenderError.invalidABI }
            guard let layout = OLEDLayout.decode(Data(finalMemory[outputPointer..<(outputPointer + outputLength)])) else { throw HUDRenderError.invalidOutput }
            diagnostics.version = layout.hudVersion
            if layout.hudVersion == nil && ["metadata", "usage", "network"].contains(input.uiPage) {
                diagnostics.reason = "módulo legado sem suporte a este painel"
                return HUDRenderResult(layout: nil, diagnostics: diagnostics)
            }
            return HUDRenderResult(layout: layout, diagnostics: diagnostics)
        } catch {
            diagnostics.reason = error is HUDRenderError ? String(describing: error) : "trap / erro Wasm"
            return HUDRenderResult(layout: nil, diagnostics: diagnostics)
        }
    }

    private static func readBoundedModule(at url: URL) -> Data? {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: maximumModuleBytes + 1) ?? Data()
            return bytes.count <= maximumModuleBytes ? bytes : nil
        } catch {
            return nil
        }
    }
}

private struct OLEDMemoryLimits: ResourceLimiter {
    func limitMemoryGrowth(to desired: Int) throws -> Bool { desired <= 4 * 1_048_576 }
    func limitTableGrowth(to desired: Int) throws -> Bool { desired <= 1024 }
}
