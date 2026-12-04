import XCTest
import Network
@testable import VisionWorker

private final class LoopbackListener: @unchecked Sendable {
    private let queue = DispatchQueue(label: "websocket.loopback.test")
    private let listener: NWListener
    private var connections: [UUID: HTTPConnection] = [:]
    init(worker: WorkerService) throws {
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        listener = try NWListener(using: NWParameters(tls: nil, tcp: tcp), on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let id = UUID()
            let http = HTTPConnection(connection: connection, queue: self.queue, worker: worker,
                onClose: { [weak self] in self?.connections.removeValue(forKey: id) })
            self.connections[id] = http; http.start()
        }
    }
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }
    func stop() {
        queue.async { [self] in
            listener.cancel()
            let sessions = Array(connections.values); connections.removeAll()
            sessions.forEach { $0.cancel() }
        }
    }
}
private final class StreamResources: @unchecked Sendable {
    private let lock = NSLock()
    private var critical = false
    func conserve(_ value: Bool) { lock.withLock { critical = value } }
    func sample() -> ResourceSample {
        lock.withLock { ResourceSample(thermal: critical ? .critical : .nominal, availableMemoryBytes: 2_000_000_000) }
    }
}
private struct LoopbackPipeline: ImagePipeline {
    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        try await execute(imageData: imageData, waitMS: waitMS, selection: .metadata)
    }
    func execute(imageData: Data, waitMS: UInt32?, selection: PipelineSelection) async throws -> PipelineOutput {
        PipelineOutput(image: ImageMetadata(width: 1, height: 1, format: "test", frameCount: 1), metadataMS: 0,
            wasm: WasmStepResult(engine: "test", status: "fallback"),
            inference: InferenceResult(embeddings: ["siglip": EmbeddingResult(model: "test", vector: Array(repeating: 0.5, count: 768))]))
    }
}
@MainActor
final class WebSocketLoopbackTests: XCTestCase {
    func testRealUpgradePersistentBinaryFramesConservationAndHTTPHealth() async throws {
        let resources = StreamResources()
        let worker = WorkerService(pipeline: LoopbackPipeline(),
            estimator: DurationEstimator(file: URL.temporaryDirectory.appending(path: UUID().uuidString)),
            sampleResources: { resources.sample() })
        await worker.setAccepting(true)
        let listener = try LoopbackListener(worker: worker)
        defer { listener.stop() }
        let port = try await listener.start()
        let socket = URLSession.shared.webSocketTask(with: try XCTUnwrap(URL(string: "ws://localhost:\(port)/ws/stream")))
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(30)); socket.cancel(with: .goingAway, reason: nil) }
            catch {}
        }
        defer { deadline.cancel(); socket.cancel(with: .normalClosure, reason: nil) }
        socket.resume()
        func response() async throws -> [String: Any] {
            let message = try await socket.receive()
            guard case .string(let text) = message else { throw StreamFailure(code: "expected_text") }
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        try await socket.send(.string(#"{"type":"configure","mode":"fifo","model_role":"siglip","max_in_flight":2}"#))
        let ready = try await response()
        XCTAssertEqual(ready["type"] as? String, "ready")
        try await socket.send(.data(Data([1, 2])))
        let malformed = try await response()
        XCTAssertEqual(malformed["code"] as? String, "truncated_frame")
        for id in UInt64(1)...3 {
            resources.conserve(id == 2)
            try await socket.send(.data(StreamProtocolTests.frame(id)))
            let result = try await response()
            XCTAssertEqual(result["frame_id"] as? UInt64, id)
            XCTAssertEqual(result["credits"] as? Int, 2)
            if id == 2 { XCTAssertEqual(result["code"] as? String, "conserving_resources") }
            else { XCTAssertEqual((result["embedding"] as? [Double])?.count, 768) }
        }
        let (data, httpResponse) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: "http://localhost:\(port)/health")))
        XCTAssertEqual((httpResponse as? HTTPURLResponse)?.statusCode, 200)
        let health = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(health["supports_ws_stream"] as? Bool, true)
        XCTAssertEqual(health["completed_jobs"] as? Int, 2)
    }
}
