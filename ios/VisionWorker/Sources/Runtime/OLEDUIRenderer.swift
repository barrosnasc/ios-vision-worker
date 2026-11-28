import Foundation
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
        let image: ImageMetadata?
        let analysis: MetadataAnalysis?
        let executedModels: [String]
        enum CodingKeys: String, CodingKey {
            case jobID = "job_id", inputBytes = "input_bytes", width, height, state, result, request, image, analysis
            case wasmModules = "wasm_modules", wasmStatus = "wasm_status", durationMS = "duration_ms", executedModels = "executed_models"
        }

        init(_ trace: JobAccessTrace) {
            jobID = trace.jobID; inputBytes = trace.inputBytes; width = trace.width; height = trace.height
            state = trace.state.rawValue; result = trace.result; wasmModules = trace.wasmModules
            wasmStatus = trace.wasmStatus; durationMS = trace.durationMS
            request = trace.request; image = trace.image; analysis = trace.analysis; executedModels = trace.executedModels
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

    enum CodingKeys: String, CodingKey {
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
         appVersion: String = "—", serverMessage: String = "—", page: OLEDPage = .overview, accessPage: Int = 0) {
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
        self.accessPage = min(max(0, accessPage), max(0, (min(snapshot.recentAccesses.count, 8) - 1) / (page == .metadata ? 1 : 4)))
        recentAccesses = snapshot.recentAccesses.suffix(8).map(Access.init)
    }

    let recentAccesses: [Access]
}

enum OLEDRowTone: String, Codable, Sendable { case normal, accent, warning, muted }

struct OLEDRow: Codable, Sendable {
    let label: String
    let value: String
    let tone: OLEDRowTone
}

struct OLEDLayout: Codable, Sendable {
    let title: String?
    let subtitle: String?
    let rows: [OLEDRow]
    let sections: [OLEDSection]?
    let showCancelButton: Bool

    enum CodingKeys: String, CodingKey { case title, subtitle, rows, sections; case showCancelButton = "show_cancel_button" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        rows = try container.decodeIfPresent([OLEDRow].self, forKey: .rows) ?? []
        sections = try container.decodeIfPresent([OLEDSection].self, forKey: .sections)
        showCancelButton = try container.decodeIfPresent(Bool.self, forKey: .showCancelButton) ?? false
    }

    static func decode(_ data: Data) -> OLEDLayout? {
        guard data.count <= OLEDUIRenderer.maximumOutputBytes,
              let layout = try? JSONDecoder().decode(OLEDLayout.self, from: data),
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

actor OLEDUIRenderer {
    static let maximumModuleBytes = 256 * 1024
    static let maximumInputBytes = 16 * 1024
    static let maximumOutputBytes = 8 * 1024
    static let maximumRows = 8
    static let maximumSections = 4
    static let maximumTextLength = 80
    private let moduleURL: URL

    init(moduleURL: URL = URL.documentsDirectory.appending(path: "ui.wasm")) {
        self.moduleURL = moduleURL
    }

    /// ABI: alloc(i32 size) -> i32; render_ui(i32 input_ptr, i32 input_len) -> i64.
    /// The i64 packs output_ptr in its high 32 bits and output_len in its low 32 bits.
    /// Both input and output are UTF-8 JSON in the module's exported `memory`.
    func render(_ input: OLEDUIInput) -> OLEDLayout? {
        guard FileManager.default.fileExists(atPath: moduleURL.path),
              let inputData = try? JSONEncoder().encode(input), inputData.count <= Self.maximumInputBytes,
              let moduleData = Self.readBoundedModule(at: moduleURL),
              let module = try? parseWasm(bytes: Array(moduleData))
        else { return nil }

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
            else { return nil }
            let inputStart = Int(inputPointer)
            guard inputStart <= memory.data.count, inputData.count <= memory.data.count - inputStart else { return nil }
            memory.withUnsafeMutableBufferPointer(offset: UInt(inputStart), count: inputData.count) { buffer in
                inputData.withUnsafeBytes { source in buffer.copyMemory(from: source) }
            }
            guard case .i64(let packed)? = try render([.i32(inputPointer), .i32(inputLength)]).first else {
                return nil
            }
            let outputPointer = Int(UInt32(truncatingIfNeeded: packed >> 32))
            let outputLength = Int(UInt32(truncatingIfNeeded: packed))
            let finalMemory = memory.data
            guard outputLength > 0, outputLength <= Self.maximumOutputBytes,
                  outputPointer <= finalMemory.count, outputLength <= finalMemory.count - outputPointer
            else { return nil }
            return OLEDLayout.decode(Data(finalMemory[outputPointer..<(outputPointer + outputLength)]))
        } catch {
            return nil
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
