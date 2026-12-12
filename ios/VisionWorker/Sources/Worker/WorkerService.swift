import Foundation

struct WorkerSnapshot: Codable, Sendable {
    let status: String
    let state: WorkerState
    let thermalState: ThermalLevel
    let availableMemoryMB: Double
    let queueDepth: Int
    let activeModel: String?
    let completedJobs: Int
    let failedJobs: Int
    let estimatedMS: Double?

    let confidence: String?
    let jobs: [JobObservation]
    let recentAccesses: [JobAccessTrace]
    var avgMS: Double? = nil
    var latencySamples: Int = 0
    var usageSeries: [UsagePoint] = []
    var modelObservation: ModelObservation = ModelObservation()
    var cancellationRequests: Int = 0
    var cancelledJobs: Int = 0
    var rejectedJobs: Int = 0
    var estimateProfile: String? = nil
    var supportedSteps: [String] = []
    var thumbnailsGenerated: Int = 0
    var supportsCancel: Bool = true
    var yoloModels: [YOLOModelStatus] = []

    var activeModels: [String] = []
    var cacheMemoryBudgetMB: Double = Double(ModelBudget.cacheMemoryBudgetBytes) / 1_048_576
    var supportsWSStream: Bool = true
    var wsEndpoint: String = "/ws/stream"
    var wsProtocolVersion: Int = 1
    var wsMaxFrameBytes: Int = 8_388_608

    enum DiscoveryKeys: String, CodingKey {
        case activeModels = "active_models", cacheMemoryBudgetMB = "cache_memory_budget_mb"
        case supportsWSStream = "supports_ws_stream", wsEndpoint = "ws_endpoint"
        case wsProtocolVersion = "ws_protocol_version", wsMaxFrameBytes = "ws_max_frame_bytes"
    }
    // O contrato HTTP exige active_model e estimated_ms mesmo quando nulos.
    func encode(to encoder: Encoder) throws {
        var discovery = encoder.container(keyedBy: DiscoveryKeys.self)
        try discovery.encode(activeModels, forKey: .activeModels)
        try discovery.encode(cacheMemoryBudgetMB, forKey: .cacheMemoryBudgetMB)
        try discovery.encode(supportsWSStream, forKey: .supportsWSStream)
        try discovery.encode(wsEndpoint, forKey: .wsEndpoint)
        try discovery.encode(wsProtocolVersion, forKey: .wsProtocolVersion)
        try discovery.encode(wsMaxFrameBytes, forKey: .wsMaxFrameBytes)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(yoloModels, forKey: .yoloModels)
        try container.encode(supportedSteps, forKey: .supportedSteps)
        try container.encode(supportsCancel, forKey: .supportsCancel)
        try container.encode(thumbnailsGenerated, forKey: .thumbnailsGenerated)
        try container.encode(modelObservation, forKey: .modelObservation)
        try container.encode(cancellationRequests, forKey: .cancellationRequests)
        try container.encode(cancelledJobs, forKey: .cancelledJobs)
        try container.encode(rejectedJobs, forKey: .rejectedJobs)
        try container.encodeIfPresent(estimateProfile, forKey: .estimateProfile)
        try container.encode(avgMS, forKey: .avgMS)
        try container.encode(latencySamples, forKey: .latencySamples)
        try container.encode(usageSeries, forKey: .usageSeries)
        try container.encode(confidence, forKey: .confidence)
        try container.encode(jobs, forKey: .jobs)
        try container.encode(recentAccesses, forKey: .recentAccesses)
        try container.encode(status, forKey: .status)
        try container.encode(state, forKey: .state)
        try container.encode(thermalState, forKey: .thermalState)
        try container.encode(availableMemoryMB, forKey: .availableMemoryMB)
        try container.encode(queueDepth, forKey: .queueDepth)
        try container.encode(activeModel, forKey: .activeModel)
        try container.encode(completedJobs, forKey: .completedJobs)
        try container.encode(failedJobs, forKey: .failedJobs)
        try container.encode(estimatedMS, forKey: .estimatedMS)
    }
}

struct JobMetrics: Codable, Sendable {
    let inputBytes: Int
    let queueWaitMS: Double
    let metadataMS: Double
    let decodeMS: Double
    let loadMS: Double
    let inferMS: Double
    let executionMS: Double
    let totalMS: Double
    var thumbnailMS: Double = 0
    var postprocessMS: Double = 0
}

struct JobRequestSummary: Codable, Sendable {
    let contentType: String
    let inputBytes: Int
    let mode: String
    let waitMS: UInt32?
    let maxBudgetMS: Double?
    // Names describe the requested stages; wasm_modules records actual attempts.
    let analysisModule: String
    var models: [String] = []
    var steps: [String] = []
    var thumbMaxSize: Int? = nil
    var thumbQuality: Double? = nil
    var detectionOptions: DetectionOptions? = nil

    enum CodingKeys: String, CodingKey {
        case contentType = "content_type", inputBytes = "input_bytes", mode, models, steps
        case detectionOptions = "detection_options"
        case thumbMaxSize = "thumb_max_size", thumbQuality = "thumb_quality"
        case waitMS = "wait_ms", maxBudgetMS = "max_budget_ms", analysisModule = "analysis_module"
    }
}

struct JobResponse: Codable, Sendable {
    let jobID: String
    let image: ImageMetadata
    let metrics: JobMetrics
    let estimatedMS: Double
    let confidence: String
    let wasm: WasmStepResult
    let request: JobRequestSummary
    var embeddings: [String: EmbeddingResult] = [:]
    var tags: [ImageTag]? = nil
    var ratings: [ImageRating]? = nil
    var executedModels: [String] = []
    var thumbnail: ThumbnailResult? = nil
    var timings: [String: Double] = [:]
    var detections: [ObjectDetection]? = nil
    var modelRole: String? = nil
    var coremlVerified: Bool? = nil
    var modelStatus: String? = nil
    var letterbox: LetterboxGeometry? = nil
    var cacheEvents: [SlotAccess] = []
    var cascadeDetections: [CascadeDetection]? = nil
    var pluginOutputs: [WasmPluginOutput]? = nil
}

struct WorkerRejection: Error, Sendable {
    let code: String
    let message: String
    let retryAfter: Int
}

enum JobState: String, Codable, Sendable {
    case queued, running, cancelling, cancelled, completed, failed
}

struct JobStatus: Encodable, Sendable {
    let jobID: UUID
    let state: JobState
    var request: JobRequestSummary? = nil
    var access: JobAccessTrace? = nil
}

/// Acceptance of cancellation is distinct from draining synchronous native work.
struct JobCancellationResult: Encodable, Sendable {
    let jobID: UUID
    let status: String
    let state: JobState?
    let capacityReleased: Bool
}

struct JobObservation: Codable, Sendable {
    let jobID: UUID
    let state: JobState
    let queueWaitMS: Double
    let queueOrder: Int
    var request: JobRequestSummary? = nil
}

struct JobAccessTrace: Codable, Sendable {
    let jobID: String
    let inputBytes: Int
    let width: Int?
    let height: Int?
    var state: JobState
    var result: String
    let wasmModules: [String]
    let wasmStatus: String?
    let durationMS: Double
    var request: JobRequestSummary? = nil
    var image: ImageMetadata? = nil
    var analysis: MetadataAnalysis? = nil
    var executedModels: [String] = []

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
}

extension JobAccessTrace {
    func cancelled() -> Self { var copy = self; copy.state = .cancelled; copy.result = "cancelled"; return copy }
}

enum JobControlError: Error {
    case duplicateID
    case cancelled(UUID)
}

actor WorkerService {
    private struct Job {
        let id: UUID
        let waitMS: UInt32?
        let selection: PipelineSelection
        let request: JobRequestSummary
        let key: EstimateKey
        let budget: Double?
        let data: Data
        let submittedAt: UInt64
        let continuation: CheckedContinuation<JobResponse, Error>
    }

    nonisolated let previews = PreviewBuffer()
    nonisolated let moduleRegistry: WasmModuleRegistry
    nonisolated let modelRegistry: DynamicModelRegistry
    private let pipeline: any ImagePipeline
    private let cache: any ModelCache
    private let sampleResources: @Sendable () -> ResourceSample
    private let maximumWaitingJobs: Int
    private var machine = WorkerStateMachine()
    private var waiting: [Job] = []
    private struct ExecutionResult: Sendable {
        let pipeline: Result<PipelineOutput, Error>
        let preview: PreviewBuffer.Capture?
    }
    private var running: (id: UUID, request: JobRequestSummary, queueWaitMS: Double, task: Task<ExecutionResult, Never>, cancelRequested: Bool)?
    private var recent: [JobStatus] = []
    private var recentAccesses: [JobAccessTrace] = []
    private let maximumRecentJobs = 64
    private var draining = false
    private var modelMaintenance = false
    private var accepting = false
    private var acceptingGeneration: UInt64 = 0
    private var completedJobs = 0
    private var failedJobs = 0
    private var thumbnailsGenerated = 0
    private var cancelledJobs = 0
    private var rejectedJobs = 0
    private var lastEstimateProfile: String?
    private var lastEstimate: DurationEstimate?
    private var telemetry = WorkerTelemetry()
    private var estimator: DurationEstimator
    private let maximumBudgetMS: Double?

    init(
        pipeline: (any ImagePipeline)? = nil,
        cache: (any ModelCache)? = nil,
        estimator: DurationEstimator = DurationEstimator(),
        maximumBudgetMS: Double? = (Bundle.main.object(forInfoDictionaryKey: "WorkerMaxBudgetMS") as? NSNumber)?.doubleValue,
        maximumWaitingJobs: Int = 2,
        moduleRegistry: WasmModuleRegistry = .shared,
        modelRegistry: DynamicModelRegistry = .shared,
        sampleResources: @escaping @Sendable () -> ResourceSample = ResourceMonitor.sample
    ) {
        self.moduleRegistry = moduleRegistry
        self.modelRegistry = modelRegistry
        self.estimator = estimator
        self.maximumBudgetMS = maximumBudgetMS
        if let pipeline {
            self.pipeline = pipeline
            self.cache = cache ?? EmptyModelCache()
        } else {
            let runner = CoreMLRunner(registry: modelRegistry, resources: sampleResources)
            self.pipeline = ImageIOPipeline(inference: runner, registry: moduleRegistry)
            self.cache = runner
        }
        self.maximumWaitingJobs = max(1, maximumWaitingJobs)
        self.sampleResources = sampleResources
    }

    func setAccepting(_ enabled: Bool) {
        acceptingGeneration &+= 1
        setAccepting(enabled, generation: acceptingGeneration)
    }

    func setAccepting(_ enabled: Bool, generation: UInt64) {
        guard generation >= acceptingGeneration else { return }
        acceptingGeneration = generation
        accepting = enabled
        if !enabled {
            let abandoned = waiting
            waiting.removeAll()
            for job in abandoned {
                finish(job, state: .cancelled, result: .failure(JobControlError.cancelled(job.id)))
            }
            running?.cancelRequested = true
            running?.task.cancel()
            Task { await cache.releaseActiveModel() }
        }
        refreshState()
    }

    func snapshot() async -> WorkerSnapshot {
        // Não fazer await entre a amostragem e a leitura dos campos mutáveis.
        var supportedSteps = await pipeline.supportedSteps()
        for profile in await cache.ggufProfiles() where !supportedSteps.contains(profile.role) {
            supportedSteps.append(profile.role)
        }
        let modules = await moduleRegistry.list()
        for module in modules where module.source == "dynamic" && module.kind != .ui {
            if let step = module.entryStep, !supportedSteps.contains(step) { supportedSteps.append(step) }
        }
        for model in await modelRegistry.list() where model.kind == "yolo" {
            if !supportedSteps.contains(model.role) { supportedSteps.append(model.role) }
        }
        let catalog = await cache.modelCatalog()
        var observation = await cache.observation
        let sample = refreshState()
        if machine.state == .conserving { Task { await cache.releaseActiveModel() } }
        let jobs = activeJobs()
        if running == nil { observation.phase = .idle; observation.requestedModel = nil }
        telemetry.sample(now: DispatchTime.now().uptimeNanoseconds, memoryMB: sample.availableMemoryMB, queueDepth: waiting.count)
        return WorkerSnapshot(
            status: accepting ? "ok" : "unavailable", state: machine.state,
            thermalState: sample.thermal, availableMemoryMB: sample.availableMemoryMB,
            queueDepth: waiting.count, activeModel: observation.activeModel,
            completedJobs: completedJobs, failedJobs: failedJobs, estimatedMS: lastEstimate?.estimatedMS,
            confidence: lastEstimate?.confidence, jobs: jobs, recentAccesses: recentAccesses,
            avgMS: telemetry.avgMS, latencySamples: telemetry.latencySamples, usageSeries: telemetry.points,
            modelObservation: observation, cancellationRequests: cancelledJobs + (running?.cancelRequested == true ? 1 : 0), cancelledJobs: cancelledJobs, rejectedJobs: rejectedJobs,
            estimateProfile: lastEstimateProfile, supportedSteps: supportedSteps, thumbnailsGenerated: thumbnailsGenerated, yoloModels: catalog, activeModels: observation.activeModels
        )
    }

    func estimate(inputBytes: Int, selection: PipelineSelection = .metadata) -> DurationEstimate {
        estimator.estimate(estimateKey(inputBytes: inputBytes, selection: selection))
    }

    func residentModels() async -> [String] { await cache.activeModels }

    func modelSelectionKinds() async -> [String: String] {
        var result = Dictionary(uniqueKeysWithValues: await modelRegistry.list().map { ($0.role, $0.kind) })
        for profile in await cache.ggufProfiles() where result[profile.role] == nil {
            result[profile.role] = profile.selectionKind
        }
        return result
    }

    func modelList() async -> [DynamicModelSummary] {
        let active = Set(await cache.activeModels)
        var result = await modelRegistry.list().map { item in
            DynamicModelSummary(role: item.role, kind: item.kind, weightClass: item.weightClass, sha256: item.sha256,
                                source: item.source, loadedInCache: active.contains(item.role), hasRollback: item.hasRollback)
        }
        let existing = Set(result.map(\.role))
        for profile in await cache.ggufProfiles() where !existing.contains(profile.role) {
            result.append(DynamicModelSummary(role: profile.role, kind: profile.kind, weightClass: "heavy",
                sha256: profile.digest, source: "documents", loadedInCache: active.contains(profile.role), hasRollback: false,
                backend: profile.backend, modelID: profile.modelID, dimension: profile.dimension, revision: profile.revision))
        }
        if let bundle = Bundle.main.resourceURL?.appending(path: "models") {
            for role in YOLOMetadata.roles + ["siglip", "dino", "ccip"] where !existing.contains(role) {
                let base = bundle.appending(path: role)
                guard FileManager.default.fileExists(atPath: base.appending(path: "model.mlmodelc").path) else { continue }
                let yolo = YOLOMetadata.roles.contains(role)
                result.append(DynamicModelSummary(role: role, kind: yolo ? "yolo" : "embedding", weightClass: yolo ? "light" : "heavy",
                    sha256: nil, source: "bundled", loadedInCache: active.contains(role), hasRollback: false))
            }
        }
        return result.sorted { $0.role < $1.role }
    }

    private func beginModelMaintenance(role: String, compiling: Bool) async throws {
        refreshState()
        guard machine.state != .conserving else { throw WorkerRejection(code: "conserving_resources", message: "Recursos insuficientes para compilar o modelo.", retryAfter: 2) }
        guard !modelMaintenance else { throw DynamicModelRegistryError.busy }
        modelMaintenance = true
        do {
            while running != nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            try Task.checkCancellation()
            refreshState()
            guard machine.state != .conserving else { throw WorkerRejection(code: "conserving_resources", message: "Recursos insuficientes para compilar o modelo.", retryAfter: 2) }
            if compiling { await cache.releaseActiveModel() }
            else { await cache.invalidate(role: role) }
            refreshState()
            guard machine.state != .conserving else { throw WorkerRejection(code: "conserving_resources", message: "Recursos insuficientes para compilar o modelo.", retryAfter: 2) }
        } catch {
            endModelMaintenance()
            throw error
        }
    }
    private func endModelMaintenance() {
        modelMaintenance = false
        if !waiting.isEmpty && !draining { draining = true; Task { await drain() } }
    }
    func installModel(role: String, metadata: DynamicModelMetadata, data: Data) async throws -> DynamicModelSummary {
        try await beginModelMaintenance(role: role, compiling: true)
        defer { endModelMaintenance() }
        return try await modelRegistry.install(role: role, metadata: metadata, zipData: data)
    }
    func rollbackModel(role: String) async throws -> DynamicModelSummary {
        try await beginModelMaintenance(role: role, compiling: false)
        defer { endModelMaintenance() }
        return try await modelRegistry.rollback(role: role)
    }
    func removeModel(role: String) async throws {
        try await beginModelMaintenance(role: role, compiling: false)
        defer { endModelMaintenance() }
        try await modelRegistry.remove(role: role)
    }

    func releaseModels() async { await cache.releaseActiveModel() }

    private func estimateKey(inputBytes: Int, selection: PipelineSelection) -> EstimateKey {
        let profile = selection.profile + (selection.includesThumbnail ? ":\(selection.thumbnailOptions.maxSize):\(selection.thumbnailOptions.quality)" : "")
        return selection.isEmpty ? EstimateKey(inputBytes: inputBytes) :
            EstimateKey(inputBytes: inputBytes, pipeline: selection.usesGGUF ? "gguf-embedding-v1" : (selection.includesThumbnail ? "image-steps-v1" : "coreml-v1"), modelID: profile)
    }

    func activeJobs() -> [JobObservation] {
        let now = DispatchTime.now().uptimeNanoseconds
        var jobs: [JobObservation] = []
        if let running {
            jobs.append(JobObservation(jobID: running.id, state: (running.cancelRequested || running.task.isCancelled) ? .cancelling : .running,
                                       queueWaitMS: running.queueWaitMS, queueOrder: 0, request: running.request))
        }
        jobs += waiting.enumerated().map { index, job in
            JobObservation(jobID: job.id, state: .queued,
                           queueWaitMS: Self.milliseconds(now - job.submittedAt), queueOrder: index + 1, request: job.request)
        }
        return jobs
    }

    func status(id: UUID) -> JobStatus? {
        if let running, running.id == id {
            return JobStatus(jobID: id, state: (running.cancelRequested || running.task.isCancelled) ? .cancelling : .running, request: running.request)
        }
        if let job = waiting.first(where: { $0.id == id }) {
            return JobStatus(jobID: id, state: .queued, request: job.request)
        }
        return recent.first { $0.jobID == id }
    }

    func cancel(id: UUID) -> JobStatus? {
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            let job = waiting.remove(at: index)
            finish(job, state: .cancelled, result: .failure(JobControlError.cancelled(id)))
        } else if let running, running.id == id {
            self.running?.cancelRequested = true
            running.task.cancel()
        }
        return status(id: id)
    }

    func cancelResult(id: UUID) -> JobCancellationResult {
        // Actor-isolated lookup + cancellation: completion cannot interleave.
        let job = cancel(id: id)
        let outcome: String
        switch job?.state {
        case .queued, .running, .cancelling, .cancelled: outcome = "canceled"
        case .completed, .failed: outcome = "already_finished"
        case nil: outcome = "not_found"
        }
        return JobCancellationResult(jobID: id, status: outcome, state: job?.state,
                                     capacityReleased: job?.state != .cancelling && job?.state != .running && job?.state != .queued)
    }

    func cancelResults(ids: [UUID]) -> [JobCancellationResult] { ids.map { cancelResult(id: $0) } }

    private func finish(_ job: Job, state: JobState, result: Result<JobResponse, Error>, trace: JobAccessTrace? = nil) {
        switch state {
        case .completed:
            completedJobs += 1
            if case .success(let response) = result, response.thumbnail != nil { thumbnailsGenerated += 1 }
        case .failed: failedJobs += 1
        case .cancelled: cancelledJobs += 1
        case .queued, .running, .cancelling: break
        }
        if recent.count == maximumRecentJobs { recent.removeFirst() }
        var reason: String?
        if case .failure(let rejection as WorkerRejection) = result { reason = rejection.code }
        let duration = Self.milliseconds(DispatchTime.now().uptimeNanoseconds - job.submittedAt)
        let access = trace ?? accessTrace(job, state: state, result: reason,
            durationMS: duration, queueWaitMS: duration)
        recent.append(JobStatus(jobID: job.id, state: state, request: job.request, access: access))
        if recentAccesses.count == maximumRecentJobs { recentAccesses.removeFirst() }
        recentAccesses.append(access)
        previews.retain(ids: Set(recentAccesses.suffix(8).map(\.jobID)))
        job.continuation.resume(with: result)
    }

    private func accessTrace(_ job: Job, state: JobState, result: String? = nil,
                             image: ImageMetadata? = nil, wasm: WasmStepResult? = nil,
                             wasmModules: [String]? = nil, wasmStatus: String? = nil,
                             durationMS: Double = 0, executedModels: [String] = [],
                             summary: InferenceSummary? = nil, metadataMS: Double? = nil,
                             queueWaitMS: Double? = nil, thumbnailMS: Double? = nil, thumbnailBytes: Int? = nil) -> JobAccessTrace {
        JobAccessTrace(jobID: job.id.uuidString, inputBytes: job.data.count,
                       width: image?.width, height: image?.height, state: state,
                       result: result ?? state.rawValue, wasmModules: wasm?.modules ?? wasmModules ?? [],
                       wasmStatus: wasm?.status ?? wasmStatus, durationMS: durationMS,
                       request: job.request, image: image, analysis: wasm?.analysis, executedModels: executedModels,
                       queueWaitMS: queueWaitMS, decodeMS: metadataMS.map { $0 + (summary?.decodeMS ?? 0) },
                       loadMS: summary?.loadMS, inferMS: summary?.inferMS, cacheEvents: summary?.cacheEvents,
                       profile: job.selection.isEmpty ? "metadata" : job.selection.profile, thumbnailMS: thumbnailMS, thumbnailBytes: thumbnailBytes)
    }

    private func failureAccessTrace(_ job: Job, error: Error, durationMS: Double, queueWaitMS: Double? = nil) -> JobAccessTrace {
        if let failure = error as? PipelineExecutionFailure {
            return accessTrace(job, state: .failed, result: (failure.cause as? InferenceError)?.code ?? (failure.cause as? WorkerRejection)?.code ?? failure.wasm.status,
                               image: failure.image, wasm: failure.wasm, durationMS: durationMS, executedModels: failure.executedModels,
                               summary: failure.inferenceSummary, metadataMS: failure.metadataMS, queueWaitMS: queueWaitMS, thumbnailMS: failure.thumbnailMS)
        }
        if let failure = error as? WasmExecutionFailure {
            return accessTrace(job, state: .failed, result: failure.result.status,
                               wasm: failure.result, durationMS: durationMS, queueWaitMS: queueWaitMS)
        }
        return accessTrace(job, state: .failed, result: error is PipelineError ? "invalid_image" : "failed",
                           durationMS: durationMS, queueWaitMS: queueWaitMS)
    }

    private func checkBudget(_ budget: Double?, key: EstimateKey, waitMS: UInt32?) throws {
        if let limit = [maximumBudgetMS, budget].compactMap({ $0 }).min() {
            let predicted = estimator.estimate(key).estimatedMS + Double(waitMS ?? 0)
            guard predicted <= limit else {
                throw WorkerRejection(code: "budget_exceeded", message: "Estimativa de \(predicted) ms excede o orçamento de \(limit) ms.", retryAfter: 1)
            }
        }
    }

    func run(
        imageData: Data, maxBudgetMS: Double? = nil, id: UUID = UUID(), waitMS: UInt32? = nil,
        contentType: String = "application/octet-stream", selection: PipelineSelection = .metadata
    ) async throws -> JobResponse {
        try Task.checkCancellation()
        let key = estimateKey(inputBytes: imageData.count, selection: selection)
        do {
            guard status(id: id) == nil else { throw JobControlError.duplicateID }
            refreshState()
            guard accepting else { throw rejection(code: "worker_inactive") }
            guard machine.state != .conserving else { throw rejection(code: "conserving") }
            guard waiting.count < maximumWaitingJobs else { throw rejection(code: "queue_full") }
            try checkBudget(maxBudgetMS, key: key, waitMS: waitMS)
        } catch {
            rejectedJobs += 1 // Only worker admission attempts; HTTP parsing is not a job.
            throw error
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiting.append(Job(
                    id: id, waitMS: waitMS, selection: selection, request: JobRequestSummary(
                        contentType: String(contentType.prefix(128)), inputBytes: imageData.count,
                        mode: selection.isEmpty ? "metadata" : (selection.models.isEmpty ? "stateless" : (selection.usesGGUF ? "gguf" : "coreml")), waitMS: waitMS, maxBudgetMS: maxBudgetMS, analysisModule: "analyze.wasm", models: selection.models, steps: selection.steps,
                        thumbMaxSize: selection.includesThumbnail ? selection.thumbnailOptions.maxSize : nil,
                        thumbQuality: selection.includesThumbnail ? selection.thumbnailOptions.quality : nil,
                        detectionOptions: selection.models.contains(where: { !["siglip", "dino", "ccip", "danbooru"].contains($0) && selection.backendProfiles[$0] == nil }) ? selection.detectionOptions : nil
                    ), key: key, budget: maxBudgetMS, data: imageData,
                    submittedAt: DispatchTime.now().uptimeNanoseconds, continuation: continuation
                ))
                if !draining {
                    // Reservar o dreno antes do Task: nenhuma reentrada pode criar outro.
                    draining = true
                    Task { await drain() }
                }
            }
        } onCancel: {
            // NWConnection cancela a Task da requisição ao fechar ou expirar a conexão.
            // Levar a mesma operação ao actor remove a espera ou sinaliza o pipeline ativo.
            Task { await self.cancel(id: id) }
        }
    }

    private func drain() async {
        while !waiting.isEmpty && !modelMaintenance {
            refreshState()
            let job = waiting.removeFirst()
            guard accepting, machine.state != .conserving else {
                let error = rejection(code: accepting ? "conserving" : "worker_inactive")
                finish(job, state: .failed, result: .failure(error))
                continue
            }
            do {
                try checkBudget(job.budget, key: job.key, waitMS: job.waitMS)
            } catch {
                finish(job, state: .failed, result: .failure(error))
                continue
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let task = Task.detached(priority: .utility) { [pipeline, previews, data = job.data, waitMS = job.waitMS, selection = job.selection] in
                do {
                    try Task.checkCancellation()
                    let output = try await pipeline.execute(imageData: data, waitMS: waitMS, selection: selection)
                    let preview = Task.isCancelled ? nil : previews.prepare(data,
                        detections: output.inference?.detections ?? [], modelRole: output.inference?.modelRole)
                    return ExecutionResult(pipeline: .success(output), preview: preview)
                } catch {
                    return ExecutionResult(pipeline: .failure(error), preview: Task.isCancelled ? nil : previews.prepare(data))
                }
            }
            telemetry.setBusy(true, now: start)
            running = (job.id, job.request, Self.milliseconds(start - job.submittedAt), task, false)
            let execution = await task.value
            let result = execution.pipeline
            let queueWaitMS = Self.milliseconds(start - job.submittedAt)
            telemetry.setBusy(false, now: DispatchTime.now().uptimeNanoseconds)
            // Cancellation and completion are linearized by this actor, even
            // if the native Task finished just before cancel reached the actor.
            let cancelled = task.isCancelled || running?.cancelRequested == true
            running = nil
            if cancelled {
                previews.remove(id: job.id.uuidString)
                let trace: JobAccessTrace
                switch result {
                case .success(let output):
                    trace = accessTrace(job, state: .cancelled, result: "cancelled", image: output.image, wasm: output.wasm,
                        durationMS: Self.milliseconds(DispatchTime.now().uptimeNanoseconds - job.submittedAt),
                        executedModels: output.inference?.executedModels ?? [], summary: output.inference?.summary ?? InferenceSummary(),
                        metadataMS: output.metadataMS, queueWaitMS: queueWaitMS)
                case .failure(let error):
                    var partial = failureAccessTrace(job, error: error,
                        durationMS: Self.milliseconds(DispatchTime.now().uptimeNanoseconds - job.submittedAt), queueWaitMS: queueWaitMS)
                    partial = partial.cancelled()
                    trace = partial
                }
                finish(job, state: .cancelled, result: .failure(JobControlError.cancelled(job.id)), trace: trace)
                continue
            }
            // No await between publishing the preview and appending its access.
            // Queued cancellation cannot prune a preview before its job is recorded.
            if let preview = execution.preview { previews.commit(preview, id: job.id.uuidString) }
            do {
                let output = try result.get()
                let end = DispatchTime.now().uptimeNanoseconds
                let executionMS = Self.milliseconds(end - start)
                let totalMS = Self.milliseconds(end - job.submittedAt)
                let times = StageTimes(decodeMS: output.metadataMS + (output.inference?.decodeMS ?? 0),
                                       loadMS: output.inference?.loadMS ?? 0, inferMS: output.inference?.inferMS ?? 0, totalMS: totalMS, thumbnailMS: output.thumbnailMS)
                if job.waitMS == nil {
                    estimator.record(times, for: job.key)
                    telemetry.recordLatency(totalMS)
                }
                let estimate = estimator.estimate(job.key)
                if job.waitMS == nil {
                    lastEstimate = estimate
                    lastEstimateProfile = (job.selection.isEmpty ? "metadata" : job.selection.profile) + " / faixa " + String(job.key.inputBucket + 1)
                }
                finish(job, state: .completed, result: .success(JobResponse(
                    jobID: job.id.uuidString, image: output.image,
                    metrics: JobMetrics(
                        inputBytes: job.data.count,
                        queueWaitMS: Self.milliseconds(start - job.submittedAt),
                        metadataMS: output.metadataMS, decodeMS: times.decodeMS,
                        loadMS: times.loadMS, inferMS: times.inferMS, executionMS: executionMS,
                        totalMS: totalMS, thumbnailMS: output.thumbnailMS, postprocessMS: output.inference?.postprocessMS ?? 0
                    ),
                    estimatedMS: estimate.estimatedMS + Double(job.waitMS ?? 0),
                    confidence: job.waitMS == nil ? estimate.confidence : "heuristic", wasm: output.wasm, request: job.request,
                    embeddings: output.inference?.embeddings ?? [:], tags: output.inference?.tags,
                    ratings: output.inference?.ratings, executedModels: output.inference?.executedModels ?? [],
                    thumbnail: output.thumbnail, timings: ["thumbnail_ms": output.thumbnailMS, "decode_ms": times.decodeMS,
                        "load_ms": times.loadMS, "infer_ms": times.inferMS, "inference_ms": times.inferMS,
                        "postprocess_ms": output.inference?.postprocessMS ?? 0, "total_ms": totalMS],
                    detections: output.inference?.detections, modelRole: output.inference?.modelRole,
                    coremlVerified: output.inference?.coremlVerified, modelStatus: output.inference?.modelStatus,
                    letterbox: output.inference?.detectionGeometry, cacheEvents: output.inference?.cacheEvents ?? [], cascadeDetections: output.inference?.cascadeDetections,
                    pluginOutputs: output.pluginOutputs
                )), trace: accessTrace(job, state: .completed, result: output.wasm.status,
                                      image: output.image, wasm: output.wasm, durationMS: totalMS,
                                      executedModels: output.inference?.executedModels ?? [], summary: output.inference?.summary ?? InferenceSummary(),
                                      metadataMS: output.metadataMS, queueWaitMS: queueWaitMS,
                                      thumbnailMS: output.thumbnailMS, thumbnailBytes: output.thumbnail?.byteSize))
            } catch {
                let cause = (error as? PipelineExecutionFailure)?.cause ?? (error as? WasmExecutionFailure)?.cause ?? error
                finish(job, state: .failed, result: .failure(cause),
                       trace: failureAccessTrace(job, error: error,
                                                 durationMS: Self.milliseconds(DispatchTime.now().uptimeNanoseconds - job.submittedAt), queueWaitMS: queueWaitMS))
            }
        }
        draining = false
        refreshState()
    }

    @discardableResult
    private func refreshState() -> ResourceSample {
        let sample = sampleResources()
        machine.update(sample: sample, isExecuting: draining)
        return sample
    }

    private func rejection(code: String) -> WorkerRejection {
        let retry = max(1, Int(ceil(min(lastEstimate?.estimatedMS ?? 5_000, 60_000) / 1_000)))
        return WorkerRejection(code: code, message: "Worker temporariamente indisponível.", retryAfter: retry)
    }

    private static func milliseconds(_ nanoseconds: UInt64) -> Double {
        Double(nanoseconds) / 1_000_000
    }
}
