import XCTest
@testable import VisionWorker

@MainActor
final class MetadataAnalysisTests: XCTestCase {
    private let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX2kAAAAASUVORK5CYII=")!

    func testBundledRealWasmAnalyzesOrientedMetadata() async throws {
        let bundled = try XCTUnwrap(Bundle.main.url(forResource: "analyze", withExtension: "wasm"))
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let runtime = MetadataWasmRuntime(localModule: missing, bundledModule: nil,
            localAnalysisModule: missing, bundledAnalysisModule: bundled)
        let image = ImageMetadata(width: 4000, height: 3000, format: "public.jpeg", frameCount: 2,
                                  orientation: 6, inputBytes: 1024, hasAlpha: false, bitDepth: 8)
        let result = try await runtime.processMetadata(image)
        let analysis = try XCTUnwrap(result.analysis)
        XCTAssertEqual(result.status, "analyzed")
        XCTAssertEqual(result.modules, ["analyze.wasm"])
        XCTAssertEqual(analysis.displayWidth, 3000)
        XCTAssertEqual(analysis.displayHeight, 4000)
        XCTAssertEqual(analysis.aspectRatio, "3:4")
        XCTAssertEqual(analysis.pixelCount, 12_000_000)
        XCTAssertEqual(analysis.flags, ["multi_frame", "oriented"])
        XCTAssertFalse(analysis.pixelsSampled)
    }

    func testRunHealthAndJobStatusPreserveRequestMetadataHistoryAndMean() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = WorkerService(estimator: DurationEstimator(file: directory.appendingPathComponent("ema.json"))) {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000)
        }
        await worker.setAccepting(true)
        let id = UUID()
        let response = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "image/png", "x-job-id": id.uuidString], body: png), worker: worker)
        XCTAssertEqual(response.status, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let request = try XCTUnwrap(json["request"] as? [String: Any])
        XCTAssertEqual(request["content_type"] as? String, "image/png")
        XCTAssertEqual(request["mode"] as? String, "metadata")
        let image = try XCTUnwrap(json["image"] as? [String: Any])
        XCTAssertEqual(image["format"] as? String, "public.png")
        XCTAssertEqual(image["frame_count"] as? Int, 1)
        XCTAssertEqual(image["input_bytes"] as? Int, png.count)
        let wasm = try XCTUnwrap(json["wasm"] as? [String: Any])
        XCTAssertEqual((wasm["analysis"] as? [String: Any])?["pixel_count"] as? Int, 1)
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.latencySamples, 1)
        let metrics = try XCTUnwrap(json["metrics"] as? [String: Any])
        XCTAssertEqual(snapshot.avgMS, metrics["total_ms"] as? Double)
        XCTAssertEqual(snapshot.recentAccesses.last?.jobID, id.uuidString)
        XCTAssertEqual(snapshot.recentAccesses.last?.request?.contentType, "image/png")
        XCTAssertEqual(snapshot.recentAccesses.last?.image?.frameCount, 1)
        XCTAssertEqual(snapshot.recentAccesses.last?.analysis?.aspectRatio, "1:1")
        let status = await PipelineRouter.route(HTTPRequest(method: "GET", path: "/pipelines/jobs/\(id)",
                                                           headers: [:], body: Data()), worker: worker)
        let statusJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: status.body) as? [String: Any])
        XCTAssertNotNil(statusJSON["request"])
        XCTAssertNotNil(statusJSON["access"])
        let wait = try await worker.run(imageData: png, waitMS: 1)
        XCTAssertEqual(wait.wasm.modules, ["wait.wasm", "analyze.wasm"])
        _ = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "image/png"], body: Data([0])), worker: worker)
        let after = await worker.snapshot()
        XCTAssertEqual(after.latencySamples, 1, "Wait tests and failures must stay outside latency mean and EMA")
        XCTAssertEqual(after.avgMS, snapshot.avgMS)
        XCTAssertNil(after.recentAccesses.last?.image)
        XCTAssertEqual(after.recentAccesses.last?.wasmModules, [])
        let health = await PipelineRouter.route(HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data()), worker: worker)
        let healthJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: health.body) as? [String: Any])
        XCTAssertNotNil(healthJSON["avg_ms"])
        XCTAssertNotNil(healthJSON["usage_series"])
    }

    func testBadLocalAnalyzerFailsWithActualAttemptAndMetadataThenRecovers() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("bad wasm".utf8).write(to: file)
        let pipeline = ImageIOPipeline(wasm: MetadataWasmRuntime(localAnalysisModule: file))
        do {
            _ = try await pipeline.execute(imageData: png)
            XCTFail("An installed invalid module must fail, without silent native fallback")
        } catch let failure as PipelineExecutionFailure {
            XCTAssertEqual(failure.image.width, 1)
            XCTAssertEqual(failure.image.inputBytes, png.count)
            XCTAssertEqual(failure.wasm.modules, ["analyze.wasm"])
            XCTAssertEqual(failure.wasm.status, "invalid_module")
            XCTAssertNil(failure.wasm.analysis)
        }
        try FileManager.default.removeItem(at: file)
        let recovered = try await pipeline.execute(imageData: png)
        XCTAssertEqual(recovered.wasm.analysis?.pixelCount, 1)
    }

    func testValidationFailureKeepsComputedMetadataInHistoryAndDoesNotEnterMean() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let validate = directory.appendingPathComponent("validate.wasm")
        try XCTUnwrap(Data(base64Encoded: "AGFzbQEAAAABBwFgAn9/AX8DAgEABwwBCHZhbGlkYXRlAAAKBgEEAEEACw==")).write(to: validate)
        let pipeline = ImageIOPipeline(wasm: MetadataWasmRuntime(localModule: validate, bundledModule: nil))
        let worker = WorkerService(pipeline: pipeline,
            estimator: DurationEstimator(file: directory.appendingPathComponent("ema.json"))) {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000)
        }
        await worker.setAccepting(true)
        let response = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "image/png"], body: png), worker: worker)
        XCTAssertEqual(response.status, 422)
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.failedJobs, 1)
        XCTAssertNil(snapshot.avgMS)
        let access = try XCTUnwrap(snapshot.recentAccesses.last)
        XCTAssertEqual(access.result, "rejected")
        XCTAssertEqual(access.wasmModules, ["analyze.wasm", "validate.wasm"])
        XCTAssertEqual(access.image?.format, "public.png")
        XCTAssertEqual(access.analysis?.pixelCount, 1)
    }
}
