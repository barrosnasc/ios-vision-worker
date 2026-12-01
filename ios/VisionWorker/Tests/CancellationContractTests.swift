import XCTest
@testable import VisionWorker

/// Deliberately drains only when released, like an in-progress synchronous
/// ImageIO/libjxl call. Cancellation must never start the next job early.
private actor CancelContractPipeline: ImagePipeline {
    private(set) var started: [UInt8] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        let value = imageData[0]
        started.append(value)
        if value == 1 && !released { await withCheckedContinuation { gate = $0 } }
        try Task.checkCancellation()
        if value == 9 { throw PipelineError.invalidImage }
        return PipelineOutput(image: ImageMetadata(width: 1, height: 1, format: "test", frameCount: 1),
            metadataMS: 0, wasm: WasmStepResult(engine: "test", status: "native", modules: [], analysis: nil))
    }
    func release() { released = true; gate?.resume(); gate = nil }
}

@MainActor
final class CancellationContractTests: XCTestCase {
    private func worker(_ pipeline: CancelContractPipeline) -> WorkerService {
        WorkerService(pipeline: pipeline, estimator: DurationEstimator(file: URL.temporaryDirectory.appending(path: UUID().uuidString)),
            maximumWaitingJobs: 1, sampleResources: { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) })
    }
    private func json(_ response: HTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }
    private func run(_ worker: WorkerService, id: UUID, value: UInt8) -> Task<HTTPResponse, Never> {
        Task { await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "image/png"], body: Data([value]), query: ["job_id": id.uuidString]), worker: worker) }
    }
    private func cancel(_ worker: WorkerService, id: UUID, delete: Bool = false) async -> HTTPResponse {
        await PipelineRouter.route(HTTPRequest(method: delete ? "DELETE" : "POST",
            path: delete ? "/jobs/\(id)" : "/jobs/\(id)/cancel", headers: [:], body: Data()), worker: worker)
    }
    private func waitUntil(_ condition: () async -> Bool) async throws {
        // Readiness is not the behavior under test. Cold simulator startup can
        // occupy the executor for several seconds; cancellation assertions below
        // remain deterministic and never rely on encode speed.
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while true {
            if await condition() { return }
            if ContinuousClock.now >= deadline { throw ReadinessError.jobStateTimeout }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testQueuedCancellationImmediatelyFreesCapacityAndRunningCancellationDrainsBeforeNext() async throws {
        let pipeline = CancelContractPipeline(), ids = [UUID(), UUID(), UUID()]
        defer { Task { await pipeline.release() } }
        let worker = worker(pipeline)
        await worker.setAccepting(true)
        let first = run(worker, id: ids[0], value: 1)
        try await waitUntil { await pipeline.started == [1] }
        let queued = run(worker, id: ids[1], value: 2)
        try await waitUntil { await worker.status(id: ids[1])?.state == .queued }
        let removed = await cancel(worker, id: ids[1], delete: true)
        XCTAssertEqual(removed.status, 200)
        XCTAssertEqual(try json(removed)["status"] as? String, "canceled")
        XCTAssertEqual(try json(removed)["capacity_released"] as? Bool, true)
        let queuedResponse = await queued.value
        XCTAssertEqual(queuedResponse.status, 409)
        let next = run(worker, id: ids[2], value: 3)
        try await waitUntil { await worker.status(id: ids[2])?.state == .queued }
        let active = await cancel(worker, id: ids[0])
        XCTAssertEqual(active.status, 202)
        XCTAssertEqual(try json(active)["status"] as? String, "canceled")
        XCTAssertEqual(try json(active)["state"] as? String, "cancelling")
        XCTAssertEqual(try json(active)["capacity_released"] as? Bool, false)
        let cancellingSnapshot = await worker.snapshot()
        XCTAssertEqual(cancellingSnapshot.cancellationRequests, 2)
        XCTAssertEqual(cancellingSnapshot.cancelledJobs, 1)
        let again = await cancel(worker, id: ids[0])
        XCTAssertEqual(again.status, 202)
        let beforeExit = await pipeline.started
        XCTAssertEqual(beforeExit, [1], "Do not overlap native operations after accepting cancel")
        await pipeline.release()
        let firstResponse = await first.value, nextResponse = await next.value
        XCTAssertEqual(firstResponse.status, 409)
        XCTAssertEqual(nextResponse.status, 200)
        XCTAssertEqual(try json(nextResponse)["job_id"] as? String, ids[2].uuidString)
        let repeatFinished = await cancel(worker, id: ids[0])
        XCTAssertEqual(try json(repeatFinished)["status"] as? String, "canceled")
        XCTAssertEqual(try json(repeatFinished)["capacity_released"] as? Bool, true)
        let jobs = await worker.activeJobs(), snapshot = await worker.snapshot()
        XCTAssertTrue(jobs.isEmpty, "Task/queued registry must be cleared on termination")
        XCTAssertEqual(snapshot.cancelledJobs, 2)
        XCTAssertEqual(snapshot.failedJobs, 0)
        XCTAssertEqual(snapshot.completedJobs, 1)
    }

    func testFinishedFailedAndUnknownJobsAreIdempotentAndHealthAdvertisesCancel() async throws {
        let worker = worker(CancelContractPipeline())
        await worker.setAccepting(true)
        let success = UUID(), failure = UUID(), missing = UUID()
        let good = await run(worker, id: success, value: 3).value
        let bad = await run(worker, id: failure, value: 9).value
        XCTAssertEqual(good.status, 200)
        XCTAssertEqual(bad.status, 422)
        for _ in 0..<2 {
            for id in [success, failure, missing] {
                let response = await cancel(worker, id: id)
                XCTAssertEqual(response.status, 200)
                XCTAssertEqual(try json(response)["status"] as? String, id == missing ? "not_found" : "already_finished")
                XCTAssertEqual(try json(response)["capacity_released"] as? Bool, true)
            }
        }
        let active = await worker.activeJobs()
        XCTAssertTrue(active.isEmpty)
        let health = await PipelineRouter.route(HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data()), worker: worker)
        XCTAssertEqual(try json(health)["supports_cancel"] as? Bool, true)
    }

    func testBatchCancellationValidatesAllIDsBeforeMutatingAndIsBounded() async throws {
        let pipeline = CancelContractPipeline(), worker = worker(pipeline)
        defer { Task { await pipeline.release() } }
        await worker.setAccepting(true)
        let id = UUID(), missing = UUID()
        let task = run(worker, id: id, value: 1)
        try await waitUntil { await pipeline.started == [1] }
        func batch(_ body: Data) async -> HTTPResponse {
            await PipelineRouter.route(HTTPRequest(method: "POST", path: "/jobs/cancel",
                headers: ["content-type": "application/json"], body: body), worker: worker)
        }
        let invalid = await batch(Data("{\"job_ids\":[\"\(id)\",\"bad\"]}".utf8))
        XCTAssertEqual(invalid.status, 400)
        let state = await worker.status(id: id)
        XCTAssertEqual(state?.state, .running)
        for body in [Data(#"{"job_ids":[]}"#.utf8), Data(repeating: 32, count: 8193),
                     try JSONSerialization.data(withJSONObject: ["job_ids": Array(repeating: missing.uuidString, count: 65)])] {
            let response = await batch(body)
            XCTAssertEqual(response.status, 400)
        }
        let response = await batch(try JSONSerialization.data(withJSONObject: ["job_ids": [id.uuidString, missing.uuidString, id.uuidString]]))
        let results = try XCTUnwrap(json(response)["results"] as? [[String: Any]])
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(results.compactMap { $0["status"] as? String }, ["canceled", "not_found", "canceled"])
        await pipeline.release()
        let cancelled = await task.value
        XCTAssertEqual(cancelled.status, 409)
    }
}

private enum ReadinessError: Error { case jobStateTimeout }
