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

@MainActor
final class WorkerServiceTests: XCTestCase {
    func testFIFOAndQueueCapacityDuringSuspendedExecution() async throws {
        let pipeline = GatedPipeline()
        let service = WorkerService(pipeline: pipeline, maximumWaitingJobs: 1, sampleResources: {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_048 * 1_048_576)
        })
        await service.setAccepting(true)
        let first = Task { try await service.run(imageData: Data([1])) }
        try await waitUntil { await pipeline.started == [1] }
        let second = Task { try await service.run(imageData: Data([2])) }
        try await waitUntil { await service.snapshot().queueDepth == 1 }
        do {
            _ = try await service.run(imageData: Data([3]))
            XCTFail("A fila cheia deve recusar admissão")
        } catch let rejection as WorkerRejection {
            XCTAssertEqual(rejection.code, "queue_full")
            XCTAssertGreaterThan(rejection.retryAfter, 0)
        }
        let startedBeforeRelease = await pipeline.started
        XCTAssertEqual(startedBeforeRelease, [1], "Reentrada do actor não pode executar o segundo job")
        await pipeline.release()
        _ = try await first.value
        _ = try await second.value
        let started = await pipeline.started
        let snapshot = await service.snapshot()
        XCTAssertEqual(started, [1, 2])
        XCTAssertEqual(snapshot.completedJobs, 2)
        XCTAssertEqual(snapshot.state, .idle)
        XCTAssertNotNil(snapshot.estimatedMS)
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

    private func waitUntil(_ predicate: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timeout esperando condição do teste")
        throw CancellationError()
    }
}
