import XCTest
@testable import VisionWorker

@MainActor
final class PhaseTwoTests: XCTestCase {
    nonisolated func testColdStartCalibrationPersistenceAndKeyIsolation() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let key = EstimateKey(inputBytes: 50)
        var estimator = DurationEstimator(file: file, minimumSamples: 2)
        XCTAssertNil(estimator.estimate(key).stages)
        estimator.record(StageTimes(decodeMS: 10, loadMS: 20, inferMS: 30, totalMS: 60), for: key)
        XCTAssertEqual(estimator.estimate(key).confidence, "heuristic")
        estimator.record(StageTimes(decodeMS: 20, loadMS: 30, inferMS: 40, totalMS: 90), for: key)
        var restored = DurationEstimator(file: file, minimumSamples: 2)
        let result = restored.estimate(key)
        XCTAssertEqual(result.confidence, "calibrated")
        XCTAssertEqual(result.samples, 2)
        XCTAssertEqual(result.estimatedMS, 66)
        XCTAssertEqual(result.stages?.decodeMS, 12)
        XCTAssertEqual(result.stages?.loadMS, 22)
        XCTAssertEqual(result.stages?.inferMS, 32)
        for other in [EstimateKey(inputBytes: 3_000_000), EstimateKey(inputBytes: 50, modelID: "m"),
                      EstimateKey(inputBytes: 50, pipeline: "other")] {
            XCTAssertEqual(restored.estimate(other).samples, 0)
        }
        try Data("broken".utf8).write(to: file)
        var recovered = DurationEstimator(file: file)
        XCTAssertEqual(recovered.estimate(key).samples, 0)
        XCTAssertEqual(recovered.estimate(key).confidence, "heuristic")
    }

    func testBudgetRefusedBeforeImageProcessing() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = WorkerService(estimator: DurationEstimator(file: file), maximumBudgetMS: 90) {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000)
        }
        await service.setAccepting(true)
        for budget in [nil, 1, 1000] as [Double?] {
            do {
                _ = try await service.run(imageData: Data([0]), maxBudgetMS: budget)
                XCTFail("Expected budget rejection")
            } catch let rejection as WorkerRejection {
                XCTAssertEqual(rejection.code, "budget_exceeded")
                XCTAssertGreaterThan(rejection.retryAfter, 0)
            }
        }
        let state = await service.snapshot()
        XCTAssertEqual(state.queueDepth, 0)
        XCTAssertEqual(state.failedJobs, 0)
    }

    func testHTTPPreflightAndClientBudget() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let worker = WorkerService(estimator: DurationEstimator(file: file)) {
            ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000)
        }
        await worker.setAccepting(true)
        let preflight = HTTPRequest(method: "POST", path: "/pipelines/estimate", headers: [:],
                                    body: Data(#"{"input_bytes":100}"#.utf8))
        let estimate = await PipelineRouter.route(preflight, worker: worker)
        XCTAssertEqual(estimate.status, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: estimate.body) as? [String: Any])
        XCTAssertEqual(json["confidence"] as? String, "heuristic")
        XCTAssertEqual(json["estimated_ms"] as? Double, 100)

        let run = HTTPRequest(method: "POST", path: "/pipelines/run",
                              headers: ["content-type": "image/png", "x-max-budget-ms": "99"],
                              body: Data(repeating: 0, count: 100))
        let rejection = await PipelineRouter.route(run, worker: worker)
        XCTAssertEqual(rejection.status, 503)
        XCTAssertEqual(rejection.headers["Retry-After"], "1")
        XCTAssertTrue(String(decoding: rejection.body, as: UTF8.self).contains("budget_exceeded"))
    }

    func testWasmFallbackThenLocalValidation() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let runtime = MetadataWasmRuntime(localModule: file, bundledModule: nil,
                                          localAnalysisModule: file.appendingPathExtension("analysis"), bundledAnalysisModule: nil)
        let square = ImageMetadata(width: 2, height: 2, format: "test", frameCount: 1)
        let native = try await runtime.processMetadata(square)
        XCTAssertEqual(native.status, "fallback")
        // (func (export "validate") (param i32 i32) (result i32) local.get 0 local.get 1 i32.eq)
        try XCTUnwrap(Data(base64Encoded: "AGFzbQEAAAABBwFgAn9/AX8DAgEABwwBCHZhbGlkYXRlAAAKCQEHACAAIAFGCw==")).write(to: file)
        let accepted = try await runtime.processMetadata(square)
        XCTAssertEqual(accepted.status, "validated")
        do {
            _ = try await runtime.processMetadata(ImageMetadata(width: 2, height: 3, format: "test", frameCount: 1))
            XCTFail("Expected rejection from Wasm")
        } catch let failure as WasmExecutionFailure {
            guard case WasmStepError.rejected = failure.cause else { throw failure }
        }
    }
}
