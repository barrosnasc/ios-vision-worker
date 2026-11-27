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

    // O contrato HTTP exige active_model e estimated_ms mesmo quando nulos.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(confidence, forKey: .confidence)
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
}

struct JobResponse: Codable, Sendable {
    let jobID: String
    let image: ImageMetadata
    let metrics: JobMetrics
    let estimatedMS: Double
    let confidence: String
    let wasm: WasmStepResult
}

struct WorkerRejection: Error, Sendable {
    let code: String
    let message: String
    let retryAfter: Int
}

actor WorkerService {
    private struct Job {
        let id: String
        let key: EstimateKey
        let budget: Double?
        let data: Data
        let submittedAt: UInt64
        let continuation: CheckedContinuation<JobResponse, Error>
    }

    private let pipeline: any ImagePipeline
    private let cache: any ModelCache
    private let sampleResources: @Sendable () -> ResourceSample
    private let maximumWaitingJobs: Int
    private var machine = WorkerStateMachine()
    private var waiting: [Job] = []
    private var draining = false
    private var accepting = false
    private var completedJobs = 0
    private var failedJobs = 0
    private var lastEstimate: DurationEstimate?
    private var estimator: DurationEstimator
    private let maximumBudgetMS: Double?

    init(
        pipeline: any ImagePipeline = ImageIOPipeline(),
        cache: any ModelCache = EmptyModelCache(),
        estimator: DurationEstimator = DurationEstimator(),
        maximumBudgetMS: Double? = (Bundle.main.object(forInfoDictionaryKey: "WorkerMaxBudgetMS") as? NSNumber)?.doubleValue,
        maximumWaitingJobs: Int = 2,
        sampleResources: @escaping @Sendable () -> ResourceSample = ResourceMonitor.sample
    ) {
        self.estimator = estimator
        self.maximumBudgetMS = maximumBudgetMS
        self.pipeline = pipeline
        self.cache = cache
        self.maximumWaitingJobs = max(1, maximumWaitingJobs)
        self.sampleResources = sampleResources
    }

    func setAccepting(_ enabled: Bool) {
        accepting = enabled
        if !enabled {
            let abandoned = waiting
            waiting.removeAll()
            for job in abandoned {
                job.continuation.resume(throwing: rejection(code: "worker_inactive"))
            }
        }
    }

    func snapshot() async -> WorkerSnapshot {
        // Não fazer await entre a amostragem e a leitura dos campos mutáveis.
        let model = await cache.activeModel
        let sample = refreshState()
        return WorkerSnapshot(
            status: accepting ? "ok" : "unavailable", state: machine.state,
            thermalState: sample.thermal, availableMemoryMB: sample.availableMemoryMB,
            queueDepth: waiting.count, activeModel: model,
            completedJobs: completedJobs, failedJobs: failedJobs, estimatedMS: lastEstimate?.estimatedMS,
            confidence: lastEstimate?.confidence
        )
    }

    func estimate(inputBytes: Int) -> DurationEstimate {
        estimator.estimate(EstimateKey(inputBytes: inputBytes))
    }

    private func checkBudget(_ budget: Double?, key: EstimateKey) throws {
        if let limit = [maximumBudgetMS, budget].compactMap({ $0 }).min() {
            let predicted = estimator.estimate(key).estimatedMS
            guard predicted <= limit else {
                throw WorkerRejection(code: "budget_exceeded", message: "Estimativa de \(predicted) ms excede o orçamento de \(limit) ms.", retryAfter: 1)
            }
        }
    }

    func run(imageData: Data, maxBudgetMS: Double? = nil) async throws -> JobResponse {
        refreshState()
        guard accepting else { throw rejection(code: "worker_inactive") }
        guard machine.state != .conserving else { throw rejection(code: "conserving") }
        guard waiting.count < maximumWaitingJobs else { throw rejection(code: "queue_full") }

        let key = EstimateKey(inputBytes: imageData.count)
        try checkBudget(maxBudgetMS, key: key)
        return try await withCheckedThrowingContinuation { continuation in
            waiting.append(Job(
                id: UUID().uuidString, key: key, budget: maxBudgetMS, data: imageData,
                submittedAt: DispatchTime.now().uptimeNanoseconds, continuation: continuation
            ))
            if !draining {
                // Reservar o dreno antes do Task: nenhuma reentrada pode criar outro.
                draining = true
                Task { await drain() }
            }
        }
    }

    private func drain() async {
        while !waiting.isEmpty {
            refreshState()
            let job = waiting.removeFirst()
            guard accepting, machine.state != .conserving else {
                job.continuation.resume(throwing: rejection(
                    code: accepting ? "conserving" : "worker_inactive"
                ))
                continue
            }
            do {
                try checkBudget(job.budget, key: job.key)
            } catch {
                job.continuation.resume(throwing: error)
                continue
            }
            let start = DispatchTime.now().uptimeNanoseconds
            do {
                let output = try await pipeline.execute(imageData: job.data)
                let end = DispatchTime.now().uptimeNanoseconds
                let executionMS = Self.milliseconds(end - start)
                let totalMS = Self.milliseconds(end - job.submittedAt)
                let times = StageTimes(decodeMS: output.metadataMS, loadMS: 0, inferMS: 0, totalMS: totalMS)
                estimator.record(times, for: job.key)
                let estimate = estimator.estimate(job.key)
                lastEstimate = estimate
                completedJobs += 1
                job.continuation.resume(returning: JobResponse(
                    jobID: job.id, image: output.image,
                    metrics: JobMetrics(
                        inputBytes: job.data.count,
                        queueWaitMS: Self.milliseconds(start - job.submittedAt),
                        metadataMS: output.metadataMS, decodeMS: times.decodeMS,
                        loadMS: times.loadMS, inferMS: times.inferMS, executionMS: executionMS,
                        totalMS: totalMS
                    ),
                    estimatedMS: estimate.estimatedMS, confidence: estimate.confidence, wasm: output.wasm
                ))
            } catch {
                failedJobs += 1
                job.continuation.resume(throwing: error)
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
