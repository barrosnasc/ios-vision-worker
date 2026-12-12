import XCTest
@testable import VisionWorker

private final class DynamicMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Data] = []
    func append(_ value: Data) { lock.withLock { values.append(value) } }
    var json: [[String: Any]] { lock.withLock { values.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } } }
}

@MainActor
final class DynamicPipelineTests: XCTestCase {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX2kAAAAASUVORK5CYII=")!
    private let success = Data(base64Encoded: "AGFzbQEAAAABDAJgAn9/AX9gAX8BfwIfAQl2aXNpb25fdjERaG9zdF93cml0ZV9vdXRwdXQAAAMCAQEFAwEAAQcQAgZtZW1vcnkCAANydW4AAQoNAQsAQQBBCxAAGkEACwsRAQBBAAsLeyJvayI6dHJ1ZX0ADQRuYW1lAQYBAANvdXQ=")!
    private let trap = Data(base64Encoded: "AGFzbQEAAAABBgFgAX8BfwMCAQAFAwEAAQcQAgZtZW1vcnkCAANydW4AAAoFAQMAAAs=")!
    private func setup(expired: Bool = false, thermal: ThermalLevel = .nominal) async throws -> (URL, WasmModuleRegistry, WorkerService) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let registry = WasmModuleRegistry(baseURL: root.appending(path: "modules"), bundled: [:])
        let missing = root.appending(path: "missing")
        let wasm = MetadataWasmRuntime(localModule: missing, bundledModule: nil, localAnalysisModule: missing, bundledAnalysisModule: nil)
        let pipeline = ImageIOPipeline(wasm: wasm, registry: registry,
            wasmDeadline: { expired ? Date(timeIntervalSince1970: 0) : Date().addingTimeInterval(10) })
        let worker = WorkerService(pipeline: pipeline, estimator: DurationEstimator(file: root.appending(path: "ema.json")), moduleRegistry: registry,
            sampleResources: { ResourceSample(thermal: thermal, availableMemoryBytes: 2_000_000_000) })
        await worker.setAccepting(true)
        return (root, registry, worker)
    }
    private func install(_ registry: WasmModuleRegistry, id: String = "plugin", bytes: Data, step: String = "custom", kind: WasmModuleKind = .pipeline) async throws {
        let manifest = WasmModuleManifest(id: id, kind: kind, abiVersion: 1, version: "1", sha256: WasmModuleRegistry.hash(bytes), entryStep: step, requires: [])
        _ = try await registry.install(id: id, manifest: manifest, wasmData: bytes)
    }
    private func request(_ worker: WorkerService) async -> HTTPResponse {
        await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "image/png"], body: png,
            query: ["steps": "custom"]), worker: worker)
    }
    func testHTTPExecutesDynamicPipelineAndReportsTrapAndAmbiguity() async throws {
        let (root, registry, worker) = try await setup()
        defer { try? FileManager.default.removeItem(at: root) }
        try await install(registry, bytes: success)
        var response = await request(worker)
        XCTAssertEqual(response.status, 200)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let output = try XCTUnwrap((body["plugin_outputs"] as? [[String: Any]])?.first)
        XCTAssertEqual(output["step"] as? String, "custom")
        XCTAssertEqual(Data(base64Encoded: output["output_base64"] as? String ?? ""), Data(#"{"ok":true}"#.utf8))
        try await install(registry, bytes: trap)
        response = await request(worker)
        XCTAssertEqual(response.status, 422)
        let error = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual((error["error"] as? [String: Any])?["code"] as? String, "wasm_trap")
        try await install(registry, id: "other", bytes: success)
        response = await request(worker)
        XCTAssertEqual(response.status, 409)
        let ambiguous = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual((ambiguous["error"] as? [String: Any])?["code"] as? String, "ambiguous_entry_step")
    }
    func testHTTPTimeout() async throws {
        let (root, registry, worker) = try await setup(expired: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await install(registry, bytes: success)
        let response = await request(worker)
        XCTAssertEqual(response.status, 503)
        let error = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual((error["error"] as? [String: Any])?["code"] as? String, "wasm_timeout")
    }
    func testHTTPConservationIsStructured() async throws {
        let (root, registry, worker) = try await setup(thermal: .critical)
        defer { try? FileManager.default.removeItem(at: root) }
        try await install(registry, bytes: success)
        let response = await request(worker)
        XCTAssertEqual(response.status, 503)
        let error = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual((error["error"] as? [String: Any])?["code"] as? String, "conserving_resources")
    }
    func testStreamTrapReturnsCreditsAndConnectionRemainsUsable() async throws {
        let (root, registry, worker) = try await setup()
        defer { try? FileManager.default.removeItem(at: root) }
        try await install(registry, bytes: trap)
        let messages = DynamicMessages()
        let session = StreamSession(worker: worker, send: { messages.append($0) })
        await session.receive(opcode: 1, payload: Data(#"{"type":"configure","mode":"fifo","model_role":"custom","max_in_flight":2}"#.utf8))
        XCTAssertEqual(messages.json.first?["type"] as? String, "ready")
        for id in UInt64(1)...2 {
            await session.receive(opcode: 2, payload: StreamProtocolTests.frame(id, image: png))
            let end = ContinuousClock.now.advanced(by: .seconds(10))
            while !messages.json.contains(where: { ($0["frame_id"] as? UInt64) == id }) {
                guard ContinuousClock.now < end else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(10))
            }
            let result = try XCTUnwrap(messages.json.last)
            XCTAssertEqual(result["type"] as? String, "error")
            XCTAssertEqual(result["code"] as? String, "wasm_trap")
            XCTAssertEqual(result["credits"] as? Int, 2)
        }
        try await install(registry, bytes: success)
        await session.receive(opcode: 2, payload: StreamProtocolTests.frame(3, image: png))
        let end = ContinuousClock.now.advanced(by: .seconds(10))
        while !messages.json.contains(where: { ($0["frame_id"] as? UInt64) == 3 }) {
            guard ContinuousClock.now < end else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(messages.json.last?["type"] as? String, "result")
        XCTAssertEqual(messages.json.last?["credits"] as? Int, 2)
        try await install(registry, id: "other", bytes: success)
        await session.receive(opcode: 2, payload: StreamProtocolTests.frame(4, image: png))
        let ambiguityEnd = ContinuousClock.now.advanced(by: .seconds(10))
        while !messages.json.contains(where: { ($0["frame_id"] as? UInt64) == 4 }) {
            guard ContinuousClock.now < ambiguityEnd else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(messages.json.last?["code"] as? String, "ambiguous_entry_step")
        XCTAssertEqual(messages.json.last?["credits"] as? Int, 2)
        await session.disconnect()
    }

    func testStreamTimeoutReturnsCreditWithoutClosing() async throws {
        let (root, registry, worker) = try await setup(expired: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await install(registry, bytes: success)
        let messages = DynamicMessages()
        let session = StreamSession(worker: worker, send: { messages.append($0) })
        await session.receive(opcode: 1, payload: Data(#"{"type":"configure","mode":"fifo","model_role":"custom","max_in_flight":2}"#.utf8))
        for id in UInt64(1)...2 {
            await session.receive(opcode: 2, payload: StreamProtocolTests.frame(id, image: png))
            let end = ContinuousClock.now.advanced(by: .seconds(10))
            while !messages.json.contains(where: { ($0["frame_id"] as? UInt64) == id }) {
                guard ContinuousClock.now < end else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(messages.json.last?["code"] as? String, "wasm_timeout")
            XCTAssertEqual(messages.json.last?["credits"] as? Int, 2)
        }
        await session.disconnect()
    }
}
