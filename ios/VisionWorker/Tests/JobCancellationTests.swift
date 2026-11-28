import XCTest
@testable import VisionWorker

private actor WaitingPipeline: ImagePipeline {
    let runtime: MetadataWasmRuntime
    private(set) var started: [UInt8] = []

    init(runtime: MetadataWasmRuntime) { self.runtime = runtime }

    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        started.append(imageData[0])
        let metadata = ImageMetadata(width: 1, height: 1, format: "test", frameCount: 1)
        let wasm = try await runtime.processMetadata(metadata, waitMS: waitMS)
        return PipelineOutput(image: metadata, metadataMS: 0, wasm: wasm)
    }
}

@MainActor
final class JobCancellationTests: XCTestCase {
    func testCancelsQueuedJobAndInterruptsRunningWasmBeforeNextJob() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let module = directory.appendingPathComponent("wait.wasm")
        // (module (import "env" "wait_ms" (func $wait (param i32) (result i32)))
        //   (func (export "wait") (param i32) local.get 0 call $wait drop))
        try XCTUnwrap(Data(base64Encoded: "AGFzbQEAAAABCgJgAX8Bf2ABfwACDwEDZW52B3dhaXRfbXMAAAMCAQEHCAEEd2FpdAABCgkBBwAgABAAGgs="))
            .write(to: module)
        let runtime = MetadataWasmRuntime(
            localModule: directory.appendingPathComponent("validate.wasm"), bundledModule: nil,
            localWaitModule: module, bundledWaitModule: nil,
            localAnalysisModule: directory.appendingPathComponent("analyze.wasm"), bundledAnalysisModule: nil
        )
        let metadata = ImageMetadata(width: 1, height: 1, format: "test", frameCount: 1)
        let waited = try await runtime.processMetadata(metadata, waitMS: 1)
        XCTAssertEqual(waited.status, "waited")

        let pipeline = WaitingPipeline(runtime: runtime)
        let worker = WorkerService(
            pipeline: pipeline, estimator: DurationEstimator(file: directory.appendingPathComponent("ema.json"))
        ) { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) }
        await worker.setAccepting(true)
        let ids = [UUID(), UUID(), UUID()]
        func run(_ index: Int, wait: String? = nil) -> Task<HTTPResponse, Never> {
            var headers = ["content-type": "image/png", "x-job-id": ids[index].uuidString]
            headers["x-wasm-wait-ms"] = wait
            let request = HTTPRequest(method: "POST", path: "/pipelines/run", headers: headers,
                                      body: Data([UInt8(index)]))
            return Task { await PipelineRouter.route(request, worker: worker) }
        }

        let running = run(0, wait: "10000")
        try await waitUntil { await pipeline.started == [0] }
        let cancelled = run(1)
        try await waitUntil { await worker.status(id: ids[1])?.state == .queued }
        let next = run(2)
        try await waitUntil { await worker.status(id: ids[2])?.state == .queued }

        let duplicate = await run(2).value
        XCTAssertEqual(duplicate.status, 409)
        func cancel(_ index: Int) async -> HTTPResponse {
            await PipelineRouter.route(HTTPRequest(
                method: "DELETE", path: "/pipelines/jobs/\(ids[index])", headers: [:], body: Data()
            ), worker: worker)
        }

        let queuedCancellation = await cancel(1)
        XCTAssertEqual(queuedCancellation.status, 200)
        let cancelledResponse = await cancelled.value
        XCTAssertEqual(cancelledResponse.status, 409)
        let beforeRelease = await pipeline.started
        XCTAssertEqual(beforeRelease, [0])

        let start = ContinuousClock.now
        let runningCancellation = await cancel(0)
        XCTAssertEqual(runningCancellation.status, 202)
        let repeatedCancellation = await cancel(0)
        XCTAssertTrue([200, 202].contains(repeatedCancellation.status))
        let interrupted = await running.value
        XCTAssertEqual(interrupted.status, 409)
        let successor = await next.value
        XCTAssertEqual(successor.status, 200)
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))

        let status = await worker.status(id: ids[0])
        let snapshot = await worker.snapshot()
        let started = await pipeline.started
        let estimate = await worker.estimate(inputBytes: 1)
        XCTAssertEqual(status?.state, .cancelled)
        XCTAssertEqual(snapshot.state, .idle)
        XCTAssertEqual(snapshot.queueDepth, 0)
        XCTAssertEqual(snapshot.completedJobs, 1)
        XCTAssertEqual(snapshot.failedJobs, 0)
        XCTAssertEqual(snapshot.cancelledJobs, 2)
        XCTAssertEqual(snapshot.rejectedJobs, 1)
        XCTAssertEqual(started, [0, 2])
        XCTAssertEqual(estimate.samples, 1)
    }

    func testCancellingRequestTaskCancelsWorkerAndDrainsFollowingJob() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let waitModule = directory.appendingPathComponent("wait.wasm")
        try XCTUnwrap(Data(base64Encoded:
            "AGFzbQEAAAABCgJgAX8Bf2ABfwACDwEDZW52B3dhaXRfbXMAAAMCAQEHCAEEd2FpdAABCgkBBwAgABAAGgs="
        )).write(to: waitModule)
        let runtime = MetadataWasmRuntime(localModule: directory.appendingPathComponent("missing.wasm"),
                                          bundledModule: nil, localWaitModule: waitModule, bundledWaitModule: nil,
                                          localAnalysisModule: directory.appendingPathComponent("analyze.wasm"), bundledAnalysisModule: nil)
        let pipeline = WaitingPipeline(runtime: runtime)
        let worker = WorkerService(pipeline: pipeline,
                                  estimator: DurationEstimator(file: directory.appendingPathComponent("ema.json"))) {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000)
        }
        await worker.setAccepting(true)
        let firstID = UUID(), nextID = UUID()
        let first = Task {
            await PipelineRouter.route(HTTPRequest(
                method: "POST", path: "/pipelines/run",
                headers: ["content-type": "image/png", "x-job-id": firstID.uuidString, "x-wasm-wait-ms": "10000"],
                body: Data([1])
            ), worker: worker)
        }
        try await waitUntil { await pipeline.started == [1] }
        let next = Task {
            await PipelineRouter.route(HTTPRequest(
                method: "POST", path: "/pipelines/run",
                headers: ["content-type": "image/png", "x-job-id": nextID.uuidString], body: Data([2])
            ), worker: worker)
        }
        try await waitUntil { await worker.status(id: nextID)?.state == .queued }
        first.cancel() // Simula o cancelamento da Task do HTTP ao fechar NWConnection.
        let disconnected = await first.value
        let following = await next.value
        XCTAssertEqual(disconnected.status, 409)
        XCTAssertEqual(following.status, 200)
        let firstStatus = await worker.status(id: firstID)
        XCTAssertEqual(firstStatus?.state, .cancelled)
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.state, .idle)
        XCTAssertEqual(snapshot.completedJobs, 1)
        XCTAssertEqual(snapshot.failedJobs, 0)
        let estimate = await worker.estimate(inputBytes: 1)
        XCTAssertEqual(estimate.samples, 1)
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timeout esperando o estado do job")
        throw CancellationError()
    }
}
