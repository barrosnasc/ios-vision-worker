import XCTest
@testable import VisionWorker

/// Portão controlado pelo teste: suspende o primeiro job sem bloquear threads.
private actor GatedPipeline: ImagePipeline {
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var started: [Int] = []

    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        started.append(Int(imageData.first ?? 0))
        if started.count == 1 {
            await withCheckedContinuation { gate = $0 }
        }
        return PipelineOutput(
            image: ImageMetadata(width: 1, height: 1, format: "test", frameCount: 1),
            metadataMS: 0, wasm: WasmStepResult(engine: "native", status: "fallback")
        )
    }

    func release() { gate?.resume(); gate = nil }
}

private actor FailThenSuccessPipeline: ImagePipeline {
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var started: [UInt8] = []

    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        started.append(imageData[0])
        if imageData[0] == 1 {
            await withCheckedContinuation { gate = $0 }
            throw PipelineError.invalidImage
        }
        return PipelineOutput(image: ImageMetadata(width: 2, height: 3, format: "image/test", frameCount: 1),
                              metadataMS: 1, wasm: WasmStepResult(engine: "native", status: "fallback", modules: ["fallback"]))
    }

    func releaseFailure() { gate?.resume(); gate = nil }
}

private actor CancellationAwarePipeline: ImagePipeline {
    private(set) var started: [UInt8] = []

    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        started.append(imageData[0])
        if imageData[0] == 1 { try await Task.sleep(for: .seconds(30)) }
        return PipelineOutput(image: ImageMetadata(width: 1, height: 1, format: "test", frameCount: 1),
                              metadataMS: 1, wasm: WasmStepResult(engine: "native", status: "fallback"))
    }
}

private struct ImmediateMetadataPipeline: ImagePipeline {
    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        PipelineOutput(image: ImageMetadata(width: 2, height: 3, format: "image/test", frameCount: 1,
                                           inputBytes: imageData.count),
                       metadataMS: 0, wasm: WasmStepResult(engine: "native", status: "fallback"))
    }
}

@MainActor
final class WorkerServiceTests: XCTestCase {
    func testHistoryEvictionAndRollingMeanKeepOnlyLast64Jobs() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let worker = WorkerService(pipeline: ImmediateMetadataPipeline(), estimator: DurationEstimator(file: file)) {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000)
        }
        await worker.setAccepting(true)
        var responses: [JobResponse] = []
        for _ in 0..<65 {
            responses.append(try await worker.run(imageData: Data([1]), contentType: "image/test"))
        }
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.recentAccesses.count, 64)
        XCTAssertEqual(snapshot.latencySamples, 64)
        XCTAssertEqual(snapshot.recentAccesses.first?.jobID, responses[1].jobID)
        XCTAssertEqual(snapshot.recentAccesses.last?.request?.contentType, "image/test")
        XCTAssertEqual(snapshot.recentAccesses.last?.image?.frameCount, 1)
        let expected = responses.dropFirst().reduce(0) { $0 + $1.metrics.totalMS } / 64
        XCTAssertEqual(try XCTUnwrap(snapshot.avgMS), expected, accuracy: 0.000001)
        let evicted = await worker.status(id: try XCTUnwrap(UUID(uuidString: responses[0].jobID)))
        XCTAssertNil(evicted)
        let retained = await worker.status(id: try XCTUnwrap(UUID(uuidString: responses[1].jobID)))
        XCTAssertNotNil(retained?.access)
    }

    func testFIFOAndQueueCapacityDuringSuspendedExecution() async throws {
        let pipeline = GatedPipeline()
        let estimateFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: estimateFile) }
        let service = WorkerService(pipeline: pipeline, estimator: DurationEstimator(file: estimateFile), maximumWaitingJobs: 1, sampleResources: {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_048 * 1_048_576)
        })
        await service.setAccepting(true)
        let first = Task { try await service.run(imageData: Data([1])) }
        try await waitUntil { await pipeline.started == [1] }
        let initialJobs = await service.activeJobs()
        let initialWait = try XCTUnwrap(initialJobs.first).queueWaitMS
        let second = Task { try await service.run(imageData: Data([2])) }
        try await waitUntil { await service.snapshot().queueDepth == 1 }
        let queuedJobs = await service.activeJobs()
        XCTAssertEqual(try XCTUnwrap(queuedJobs.first).queueWaitMS, initialWait,
                       "A espera do ativo deve parar de crescer quando começa a execução")
        do {
            _ = try await service.run(imageData: Data([3]))
            XCTFail("A fila cheia deve recusar admissão")
        } catch let rejection as WorkerRejection {
            XCTAssertEqual(rejection.code, "queue_full")
            XCTAssertGreaterThan(rejection.retryAfter, 0)
        }
        let admissionSnapshot = await service.snapshot()
        XCTAssertEqual(admissionSnapshot.rejectedJobs, 1)
        XCTAssertEqual(admissionSnapshot.failedJobs, 0)
        let startedBeforeRelease = await pipeline.started
        XCTAssertEqual(startedBeforeRelease, [1], "Reentrada do actor não pode executar o segundo job")
        await pipeline.release()
        _ = try await first.value
        _ = try await second.value
        let started = await pipeline.started
        let snapshot = await service.snapshot()
        XCTAssertEqual(started, [1, 2])
        XCTAssertEqual(snapshot.completedJobs, 2)
        XCTAssertEqual(snapshot.failedJobs, 0, "Recusa por fila cheia não é job admitido")
        XCTAssertEqual(snapshot.state, .idle)
        XCTAssertNotNil(snapshot.estimatedMS)
        XCTAssertEqual(snapshot.recentAccesses.count, 2)
        XCTAssertEqual(snapshot.recentAccesses.last?.inputBytes, 1)
        XCTAssertEqual(snapshot.recentAccesses.last?.width, 1)
        let estimate = await service.estimate(inputBytes: 1)
        XCTAssertEqual(estimate.samples, 2)
    }

    func testQueuedJobRechecksBudgetAfterPrecedingMeasurement() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var estimator = DurationEstimator(file: file)
        estimator.record(StageTimes(decodeMS: 0, loadMS: 0, inferMS: 0, totalMS: 0),
                         for: EstimateKey(inputBytes: 1))
        let pipeline = GatedPipeline()
        let service = WorkerService(pipeline: pipeline, estimator: estimator) {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000)
        }
        await service.setAccepting(true)
        let first = Task { try await service.run(imageData: Data([1])) }
        try await waitUntil { await pipeline.started == [1] }
        let queued = Task { try await service.run(imageData: Data([2]), maxBudgetMS: 0) }
        try await waitUntil { await service.snapshot().queueDepth == 1 }
        await pipeline.release()
        _ = try await first.value
        do {
            _ = try await queued.value
            XCTFail("A nova estimativa deve bloquear o segundo job")
        } catch let rejection as WorkerRejection {
            XCTAssertEqual(rejection.code, "budget_exceeded")
        }
        let started = await pipeline.started
        XCTAssertEqual(started, [1])
        let snapshot = await service.snapshot()
        XCTAssertEqual(snapshot.completedJobs, 1)
        XCTAssertEqual(snapshot.failedJobs, 1, "Falha após admissão deve ser contada")
        let estimate = await service.estimate(inputBytes: 1)
        XCTAssertEqual(estimate.samples, 2, "A falha de orçamento não deve adicionar amostra EMA")
    }

    func testConservationRejectsBeforeExecution() async {
        let pipeline = GatedPipeline()
        let service = WorkerService(pipeline: pipeline, sampleResources: {
            ResourceSample(thermal: .critical, availableMemoryBytes: 2_048 * 1_048_576)
        })
        await service.setAccepting(true)
        do {
            _ = try await service.run(imageData: Data([1]))
            XCTFail("A conservação deve recusar admissão")
        } catch let rejection as WorkerRejection {
            XCTAssertEqual(rejection.code, "conserving")
        } catch { XCTFail("Erro inesperado: \(error)") }
        let started = await pipeline.started
        XCTAssertTrue(started.isEmpty)
    }

    func testMetadataFailureDoesNotStrandQueuedJobOrWorkerState() async throws {
        let pipeline = FailThenSuccessPipeline()
        let estimatorFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: estimatorFile) }
        let service = WorkerService(pipeline: pipeline, estimator: DurationEstimator(file: estimatorFile)) {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000)
        }
        await service.setAccepting(true)
        let failedID = UUID(), successID = UUID()
        let failed = Task {
            await PipelineRouter.route(HTTPRequest(
                method: "POST", path: "/pipelines/run",
                headers: ["content-type": "image/png", "x-job-id": failedID.uuidString], body: Data([1])
            ), worker: service)
        }
        try await waitUntil { await pipeline.started == [1] }
        let succeeding = Task {
            await PipelineRouter.route(HTTPRequest(
                method: "POST", path: "/pipelines/run",
                headers: ["content-type": "image/png", "x-job-id": successID.uuidString], body: Data([2])
            ), worker: service)
        }
        try await waitUntil { await service.status(id: successID)?.state == .queued }
        await pipeline.releaseFailure()
        let failedResponse = await failed.value
        let successResponse = await succeeding.value
        XCTAssertEqual(failedResponse.status, 422)
        XCTAssertEqual(successResponse.status, 200)
        let snapshot = await service.snapshot()
        XCTAssertEqual(snapshot.state, .idle)
        XCTAssertEqual(snapshot.queueDepth, 0)
        XCTAssertEqual(snapshot.failedJobs, 1)
        XCTAssertEqual(snapshot.completedJobs, 1)
        let estimate = await service.estimate(inputBytes: 1)
        XCTAssertEqual(estimate.samples, 1, "Somente o job concluído entra na EMA")
        XCTAssertEqual(estimate.confidence, "heuristic")
    }

    func testBackgroundDeactivationCancelsAcceptedJobsAndIgnoresStaleLifecycleEvents() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pipeline = CancellationAwarePipeline()
        let worker = WorkerService(pipeline: pipeline,
                                  estimator: DurationEstimator(file: directory.appendingPathComponent("ema.json"))) {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000)
        }
        await worker.setAccepting(true, generation: 10)
        let ids = [UUID(), UUID(), UUID()]
        let first = Task { try await worker.run(imageData: Data([1]), id: ids[0]) }
        try await waitUntil { await pipeline.started == [1] }
        let second = Task { try await worker.run(imageData: Data([2]), id: ids[1]) }
        try await waitUntil { await worker.status(id: ids[1])?.state == .queued }
        let third = Task { try await worker.run(imageData: Data([3]), id: ids[2]) }
        try await waitUntil {
            let snapshot = await worker.snapshot()
            return snapshot.queueDepth == 2
        }

        await worker.setAccepting(false, generation: 11)
        for job in [first, second, third] {
            do { _ = try await job.value; XCTFail("Background deve cancelar o job admitido") }
            catch {}
        }
        try await waitUntil { await worker.snapshot().state == .idle }
        let cancelled = await worker.snapshot()
        XCTAssertEqual(cancelled.queueDepth, 0)
        XCTAssertEqual(cancelled.completedJobs, 0)
        XCTAssertEqual(cancelled.failedJobs, 0)
        let cancelledEstimate = await worker.estimate(inputBytes: 1)
        XCTAssertEqual(cancelledEstimate.samples, 0)
        let firstStatus = await worker.status(id: ids[0])
        let secondStatus = await worker.status(id: ids[1])
        let thirdStatus = await worker.status(id: ids[2])
        XCTAssertEqual(firstStatus?.state, .cancelled)
        XCTAssertEqual(secondStatus?.state, .cancelled)
        XCTAssertEqual(thirdStatus?.state, .cancelled)

        await worker.setAccepting(true, generation: 12)
        await worker.setAccepting(false, generation: 11) // callback atrasado de lifecycle anterior
        let recovered = try await worker.run(imageData: Data([4]))
        XCTAssertEqual(recovered.image.width, 1)
        let ready = await worker.snapshot()
        XCTAssertEqual(ready.state, .idle)
        XCTAssertEqual(ready.completedJobs, 1)
        XCTAssertEqual(ready.failedJobs, 0)
        let recoveredEstimate = await worker.estimate(inputBytes: 1)
        XCTAssertEqual(recoveredEstimate.samples, 1)
    }

    private func waitUntil(_ predicate: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timeout esperando condição do teste")
        throw CancellationError()
    }
}
