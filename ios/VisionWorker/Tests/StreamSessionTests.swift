import XCTest
@testable import VisionWorker

private final class StreamMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Data] = []
    func append(_ data: Data) { lock.withLock { values.append(data) } }
    var messages: [[String: Any]] { lock.withLock { values.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } } }
}
private actor StreamTestPipeline: ImagePipeline {
    private(set) var started: [UInt8] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    func release() { released = true; gate?.resume(); gate = nil }
    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        try await execute(imageData: imageData, waitMS: waitMS, selection: .metadata)
    }
    func execute(imageData: Data, waitMS: UInt32?, selection: PipelineSelection) async throws -> PipelineOutput {
        started.append(imageData[0])
        if !released { await withCheckedContinuation { gate = $0 } }
        try Task.checkCancellation()
        let role = selection.models.first ?? "siglip"
        var inference = InferenceResult(executedModels: selection.models)
        if YOLOMetadata.roles.contains(role) { inference.detections = []; inference.modelRole = role }
        else { inference.embeddings[role] = EmbeddingResult(model: role, vector: Array(repeating: 0.5, count: 768)) }
        return PipelineOutput(image: ImageMetadata(width: 1, height: 1, format: "test", frameCount: 1), metadataMS: 0,
            wasm: WasmStepResult(engine: "test", status: "fallback"), inference: inference)
    }
}
@MainActor
final class StreamSessionTests: XCTestCase {
    private func worker(_ pipeline: StreamTestPipeline, thermal: ThermalLevel = .nominal) -> WorkerService {
        WorkerService(pipeline: pipeline, estimator: DurationEstimator(file: URL.temporaryDirectory.appending(path: UUID().uuidString)),
            sampleResources: { ResourceSample(thermal: thermal, availableMemoryBytes: 2_000_000_000) })
    }
    private func configure(_ session: StreamSession, mode: String = "fifo", role: String = "siglip") async {
        await session.receive(opcode: 1, payload: Data("{\"type\":\"configure\",\"mode\":\"\(mode)\",\"model_role\":\"\(role)\",\"max_in_flight\":2}".utf8))
    }
    private func frame(_ session: StreamSession, _ id: UInt64, cancel: Bool = false) async {
        await session.receive(opcode: 2, payload: StreamProtocolTests.frame(id, type: cancel ? 2 : 1, image: Data([UInt8(id)])))
    }
    private func until(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !(await predicate()) {
            if ContinuousClock.now >= deadline { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func testFIFOForYOLOAndEmbeddingsReturnsCreditsAndRejectsThirdFrame() async throws {
        for role in ["plate_full3", "siglip", "dino", "ccip"] {
            let pipeline = StreamTestPipeline(), messages = StreamMessages(), worker = worker(pipeline)
            await worker.setAccepting(true)
            let session = StreamSession(worker: worker, send: { messages.append($0) })
            await configure(session, role: role)
            XCTAssertEqual(messages.messages.first?["type"] as? String, "ready")
            await frame(session, 1)
            try await until { await pipeline.started == [1] }
            await frame(session, 2); await frame(session, 3)
            XCTAssertEqual(messages.messages.last?["code"] as? String, "no_credits")
            XCTAssertEqual(messages.messages.last?["credits"] as? Int, 0)
            await pipeline.release()
            try await until { messages.messages.filter { $0["type"] as? String == "result" }.count == 2 }
            let results = messages.messages.filter { $0["type"] as? String == "result" }
            XCTAssertEqual(results.compactMap { $0["frame_id"] as? Int }, [1, 2])
            XCTAssertEqual(results.compactMap { $0["credits"] as? Int }, [1, 2])
            if role != "plate_full3" { XCTAssertEqual((results[0]["embedding"] as? [Double])?.count, 768) }
            await session.disconnect()
        }
    }
    func testLatestDiscardsIntermediateAndSharesSerialExecutorWithHTTP() async throws {
        let pipeline = StreamTestPipeline(), messages = StreamMessages(), worker = worker(pipeline)
        await worker.setAccepting(true)
        let session = StreamSession(worker: worker, send: { messages.append($0) })
        await configure(session, mode: "latest", role: "vehicle_full")
        await frame(session, 1)
        try await until { await pipeline.started == [1] }
        await frame(session, 2); await frame(session, 3)
        let http = Task { try await worker.run(imageData: Data([9])) }
        try await until { await worker.snapshot().queueDepth == 1 }
        await pipeline.release(); _ = try await http.value
        try await until { messages.messages.filter { $0["type"] as? String == "result" }.count == 2 }
        let started = await pipeline.started
        XCTAssertEqual(started, [1, 9, 3])
        let results = messages.messages.filter { $0["type"] as? String == "result" }
        XCTAssertEqual(results.first?["dropped_since_last"] as? Int, 1)
        XCTAssertEqual(results.last?["frame_id"] as? Int, 3)
        await session.disconnect()
    }
    func testFrameCancellationKeepsActiveReservedUntilNativeExit() async throws {
        let pipeline = StreamTestPipeline(), messages = StreamMessages(), worker = worker(pipeline)
        await worker.setAccepting(true)
        let session = StreamSession(worker: worker, send: { messages.append($0) })
        await configure(session); await frame(session, 1)
        try await until { await pipeline.started == [1] }
        await frame(session, 2); await frame(session, 2, cancel: true)
        XCTAssertEqual(messages.messages.last?["credits"] as? Int, 1)
        await frame(session, 1, cancel: true); await frame(session, 3)
        try await until { await worker.activeJobs().first?.state == .cancelling }
        let before = await pipeline.started
        XCTAssertEqual(before, [1])
        await pipeline.release()
        try await until { messages.messages.contains { $0["frame_id"] as? Int == 3 && $0["type"] as? String == "result" } }
        let after = await pipeline.started
        XCTAssertEqual(after, [1, 3])
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.cancelledJobs, 1); XCTAssertEqual(snapshot.failedJobs, 0)
        await session.disconnect()
    }
    func testConservationErrorsLeaveSessionConfiguredAndReturnCredits() async throws {
        let messages = StreamMessages(), worker = worker(StreamTestPipeline(), thermal: .critical)
        await worker.setAccepting(true)
        let session = StreamSession(worker: worker, send: { messages.append($0) })
        await configure(session)
        for id in UInt64(1)...2 {
            await frame(session, id)
            try await until { messages.messages.contains { $0["frame_id"] as? UInt64 == id } }
            XCTAssertEqual(messages.messages.last?["code"] as? String, "conserving_resources")
            XCTAssertEqual(messages.messages.last?["retryable"] as? Bool, true)
            XCTAssertEqual(messages.messages.last?["credits"] as? Int, 2)
        }
        await session.disconnect()
    }
    func testDisconnectDropsPrefetchAndCancelsActiveWithoutStartingNext() async throws {
        let pipeline = StreamTestPipeline(), messages = StreamMessages(), worker = worker(pipeline)
        await worker.setAccepting(true)
        let session = StreamSession(worker: worker, send: { messages.append($0) })
        await configure(session); await frame(session, 1)
        try await until { await pipeline.started == [1] }
        await frame(session, 2); await session.disconnect()
        await pipeline.release()
        try await until { await worker.activeJobs().isEmpty }
        let started = await pipeline.started
        XCTAssertEqual(started, [1]); XCTAssertEqual(messages.messages.count, 1)
    }
    func testHealthDiscoveryIsAdditive() async throws {
        let worker = worker(StreamTestPipeline())
        let response = await PipelineRouter.route(HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data()), worker: worker)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertTrue(json["active_model"] is NSNull)
        XCTAssertEqual(json["active_models"] as? [String], [])
        XCTAssertEqual(json["supports_ws_stream"] as? Bool, true)
        XCTAssertEqual(json["ws_endpoint"] as? String, "/ws/stream")
        XCTAssertEqual(json["ws_protocol_version"] as? Int, 1)
        XCTAssertEqual(json["ws_max_frame_bytes"] as? Int, 8_388_608)
        XCTAssertEqual(json["cache_memory_budget_mb"] as? Double, 768)
    }
}
