import XCTest
import CoreML
@testable import VisionWorker

@MainActor
final class YOLODetectionTests: XCTestCase {
    private let resources: @Sendable () -> ResourceSample = { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) }
    private var png: Data { Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC")! }
    private func fixtures() throws -> URL { try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Fixtures", withExtension: nil)) }
    private func wasm() -> MetadataWasmRuntime {
        let missing = URL.temporaryDirectory.appending(path: UUID().uuidString)
        return MetadataWasmRuntime(localModule: missing, bundledModule: nil, localAnalysisModule: missing, bundledAnalysisModule: nil)
    }
    private func worker(_ inference: any ImageInference) -> WorkerService {
        WorkerService(pipeline: ImageIOPipeline(wasm: wasm(), inference: inference), cache: inference,
            estimator: DurationEstimator(file: URL.temporaryDirectory.appending(path: UUID().uuidString)), sampleResources: resources)
    }
    private func json(_ response: HTTPResponse) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any]) }
    private func decode(_ columns: [[Float]], options: DetectionOptions = DetectionOptions(),
                        geometry: LetterboxGeometry = LetterboxGeometry(width: 1280, height: 720)) throws -> [ObjectDetection] {
        try YOLOPostprocessor.detections(shape: [1, 6, 8400], labels: ["car", "bus"], geometry: geometry,
            options: options, value: { channel, anchor in anchor < columns.count ? columns[anchor][channel] : 0 })
    }

    func testDecodeClassAwareNMSConfidenceAndLetterboxCoordinates() throws {
        let result = try decode([[320, 320, 160, 80, 0.9, 0.1], [320, 320, 160, 80, 0.8, 0.1],
                                 [320, 320, 160, 80, 0.1, 0.7], [200, 200, 10, 10, 0.2, 0.1]])
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.map(\.label), ["car", "bus"])
        XCTAssertEqual(result.map(\.classID), [0, 1])
        XCTAssertEqual(result[0].confidence, 0.9, accuracy: 0.00001)
        XCTAssertEqual(result[0].bboxPx, DetectionBox(x: 480, y: 280, width: 320, height: 160))
        XCTAssertEqual(result[0].bboxNorm.x, 0.375, accuracy: 0.00001)
        XCTAssertEqual(result[0].bboxNorm.y, 280 / 720, accuracy: 0.00001)
        XCTAssertEqual(result[0].bboxNorm.width, 0.25, accuracy: 0.00001)
    }
    func testClassAgnosticNMSAndThresholdsAreConfigurable() throws {
        let columns: [[Float]] = [[320, 320, 100, 100, 0.9, 0.1], [320, 320, 100, 100, 0.1, 0.8]]
        XCTAssertEqual(try decode(columns, options: DetectionOptions(classAgnostic: true)).count, 1)
        XCTAssertEqual(try decode(columns, options: DetectionOptions(confidence: 0.95)).count, 0)
        XCTAssertEqual(try decode(columns, options: DetectionOptions(iou: 1, classAgnostic: true)).count, 2)
    }
    func testClipPaddingAndStableScoreOrder() throws {
        let columns: [[Float]] = [[10, 150, 40, 40, 0.8, 0], [400, 400, 20, 20, 0.8, 0], [10, 10, 5, 5, 0.7, 0]]
        let result = try decode(columns)
        XCTAssertEqual(result.count, 2) // padding-only box is removed
        XCTAssertEqual(result[0].bboxPx.x, 0)
        XCTAssertEqual(result[0].bboxPx.y, 0)
        XCTAssertTrue(result.allSatisfy { $0.bboxNorm.x >= 0 && $0.bboxNorm.x + $0.bboxNorm.width <= 1 })
    }
    func testInvalidShapesScoresAndOptionsFailExplicitly() throws {
        XCTAssertThrowsError(try YOLOPostprocessor.detections(shape: [1, 6, 100], labels: ["car", "bus"],
            geometry: LetterboxGeometry(width: 640, height: 640), options: DetectionOptions(), value: { _, _ in 0 }))
        for value in [Float.nan, Float.infinity, -1, 1.1] {
            XCTAssertThrowsError(try decode([[320, 320, 10, 10, value, 0]]))
        }
        XCTAssertThrowsError(try decode([[320, 320, -1, 10, 0.9, 0]]))
        XCTAssertThrowsError(try DetectionOptions(confidence: .nan).validate())
        XCTAssertThrowsError(try DetectionOptions(iou: 1.1).validate())
    }
    func testPreprocessRGBNCHWPaddingAndEXIFDimensions() throws {
        let source = RGBImage(width: 2, height: 1, pixels: [255, 0, 0, 0, 255, 0])
        let (values, geometry) = try YOLOPreprocessor.tensor(source)
        XCTAssertEqual(geometry.top, 160)
        XCTAssertEqual(geometry.left, 0)
        XCTAssertEqual(values.count, 3 * 640 * 640)
        XCTAssertEqual(values[0], Float(114) / 255)
        XCTAssertEqual(values[160 * 640], 1)
        XCTAssertEqual(values[640 * 640 + 160 * 640], 0)
        let rotated = ImagePreprocessor.orient(source, orientation: 6)
        let (_, portrait) = try YOLOPreprocessor.tensor(rotated)
        XCTAssertEqual(portrait.width, 1)
        XCTAssertEqual(portrait.height, 2)
        XCTAssertEqual(portrait.left, 160)
        XCTAssertEqual(portrait.top, 0)
    }
    func testCancellationStopsPreprocessAndPostprocess() throws {
        let flag = PipelineCancellation()
        flag.cancel()
        XCTAssertThrowsError(try YOLOPreprocessor.tensor(RGBImage(width: 1, height: 1, pixels: [0, 0, 0]), check: flag.check))
        XCTAssertThrowsError(try YOLOPostprocessor.detections(shape: [1, 5, 8400], labels: ["plate"],
            geometry: LetterboxGeometry(width: 640, height: 640), options: DetectionOptions(), value: { _, _ in 0 }, check: flag.check))
    }
    func testStridedMLMultiArrayIsReadByChannelAndAnchor() throws {
        let count = 6 * 8400
        let pointer = UnsafeMutablePointer<Float>.allocate(capacity: count)
        pointer.initialize(repeating: 0, count: count)
        let array = try MLMultiArray(dataPointer: UnsafeMutableRawPointer(pointer), shape: [1, 6, 8400], dataType: .float32,
            strides: [NSNumber(value: count), 1, 6], deallocator: { $0.assumingMemoryBound(to: Float.self).deallocate() })
        for (channel, value) in [Float(320), 320, 160, 80, 0.9, 0.1].enumerated() { pointer[channel] = value }
        let result = try YOLOPostprocessor.detections(array, labels: ["car", "bus"],
            geometry: LetterboxGeometry(width: 640, height: 640), options: DetectionOptions(), check: {})
        XCTAssertEqual(result.first?.label, "car")
        XCTAssertEqual(result.first?.bboxPx, DetectionBox(x: 240, y: 280, width: 160, height: 80))
    }
    func testYOLOSelectionAliasesAndModelRestriction() throws {
        XCTAssertEqual(try PipelineSelection.parse(models: "vehicle_full", steps: "yolo").models, ["vehicle_full"])
        XCTAssertEqual(try PipelineSelection.parse(models: nil, steps: "yolo11").models, ["yolo11n"])
        XCTAssertEqual(try PipelineSelection.parse(models: "siglip,plate_full3", steps: nil).models, ["siglip", "plate_full3"])
        XCTAssertThrowsError(try PipelineSelection.parse(models: "vehicle_full", steps: "plate_full3"))
        XCTAssertThrowsError(try PipelineSelection.parse(models: "vehicle_full,plate_full3", steps: nil))
    }
    func testInputFormatsPreserveJobIDAndDetectionOptions() throws {
        let id = UUID()
        let raw = try PipelineInput.parse(HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "image/png", "x-job-id": id.uuidString],
            body: png, query: ["model_role": "vehicle_full", "steps": "yolo", "conf_threshold": "0.4", "iou_threshold": "0.3", "compute_units": "cpu_gpu"]))
        XCTAssertEqual(raw.jobID, id)
        XCTAssertEqual(raw.selection.detectionOptions.confidence, 0.4)
        XCTAssertEqual(raw.selection.modelSelection.detectionOptions.compute, .cpuGPU)
        let payload = try JSONSerialization.data(withJSONObject: ["image_base64": png.base64EncodedString(), "model_role": "plate_full3",
            "job_id": id.uuidString, "conf_threshold": 0.3, "class_agnostic": true, "fallback_cpu": false])
        let input = try PipelineInput.parse(HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "application/json"], body: payload))
        XCTAssertEqual(input.jobID, id)
        XCTAssertEqual(input.selection.models, ["plate_full3"])
        XCTAssertTrue(input.selection.detectionOptions.classAgnostic)
        XCTAssertFalse(input.selection.detectionOptions.fallbackCPU)
        let fields = ["model_role": "plate_full3", "steps": "yolo", "job_id": id.uuidString, "conf_threshold": "0.3", "iou_threshold": "0.4", "compute_units": "cpu_only", "class_agnostic": "true", "fallback_cpu": "false"]
        var multipart = Data()
        for (key, value) in fields { multipart.append(Data("--yolo\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8)) }
        multipart.append(Data("--yolo\r\nContent-Disposition: form-data; name=\"image\"; filename=\"a.png\"\r\n\r\n".utf8))
        multipart.append(png); multipart.append(Data("\r\n--yolo--\r\n".utf8))
        let form = try PipelineInput.parse(HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "multipart/form-data; boundary=yolo"], body: multipart))
        XCTAssertEqual(form.jobID, id)
        XCTAssertEqual(form.selection.models, ["plate_full3"])
        XCTAssertEqual(form.selection.detectionOptions.iou, 0.4)
    }
    func testInvalidDetectionParametersAreRejectedBeforeAdmission() async throws {
        let runner = CoreMLRunner(directory: try fixtures(), resources: resources), worker = worker(runner)
        await worker.setAccepting(true)
        for fields in [["models": "plate_full3", "conf_threshold": "nan"], ["models": "plate_full3", "iou_threshold": "2"],
                       ["models": "plate_full3", "compute_units": "bogus"], ["models": "siglip", "conf_threshold": "0.3"]] {
            let response = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "image/png"], body: png, query: fields), worker: worker)
            XCTAssertEqual(response.status, 400)
        }
        let state = await worker.snapshot()
        XCTAssertEqual(state.completedJobs, 0); XCTAssertEqual(state.failedJobs, 0)
    }
    func testSingleSlotSwitchesEmbeddingYOLOAndComputePolicy() async throws {
        let strict = DetectionOptions(compute: .cpuGPU, fallbackCPU: false)
        XCTAssertTrue(strict.acceptsCachedCompute(.cpuGPU))
        XCTAssertFalse(strict.acceptsCachedCompute(.cpuOnly), "Do not reuse a CPU fallback when the next request forbids fallback")
        XCTAssertTrue(DetectionOptions(compute: .cpuGPU).acceptsCachedCompute(.cpuOnly))
        XCTAssertFalse(DetectionOptions(compute: .cpuGPU).acceptsCachedCompute(.cpuNE))
        let runner = CoreMLRunner(directory: try fixtures(), resources: resources)
        let pipeline = ImageIOPipeline(wasm: wasm(), inference: runner)
        for (index, role) in ["siglip", "yolo11n", "vehicle_full", "plate_full3", "siglip"].enumerated() {
            let output = try await pipeline.execute(imageData: png, waitMS: nil, selection: PipelineSelection.parse(models: role, steps: nil))
            let inference = try XCTUnwrap(output.inference)
            XCTAssertEqual(inference.cacheEvents.count, 1)
            XCTAssertEqual(inference.cacheEvents[0].disposition, index == 0 ? .loaded : .switched)
            let observation = await runner.observation
            XCTAssertEqual(observation.activeModel, role)
            XCTAssertEqual(observation.slotMetrics.switches, index)
            XCTAssertEqual(observation.slotMetrics.coldLoads, index + 1)
            if YOLOMetadata.roles.contains(role) { XCTAssertEqual(inference.modelRole, role) }
            XCTAssertEqual(observation.coremlVerified, role == "siglip")
        }
        var selection = try PipelineSelection.parse(models: "plate_full3", steps: nil)
        _ = try await pipeline.execute(imageData: png, waitMS: nil, selection: selection)
        let warm = try await pipeline.execute(imageData: png, waitMS: nil, selection: selection)
        XCTAssertEqual(warm.inference?.cacheEvents.first?.disposition, .reused)
        selection.detectionOptions.compute = .cpuGPU
        let changed = try await pipeline.execute(imageData: png, waitMS: nil, selection: selection)
        XCTAssertEqual(changed.inference?.cacheEvents.first?.disposition, .switched)
        await runner.releaseActiveModel()
        let cleared = await runner.observation
        XCTAssertNil(cleared.activeModel); XCTAssertNil(cleared.coremlVerified)
    }
    func testHealthCatalogRealPredictionAndFinishedCancellation() async throws {
        let runner = CoreMLRunner(directory: try fixtures(), resources: resources), worker = worker(runner)
        await worker.setAccepting(true)
        let health = try json(await PipelineRouter.route(HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data()), worker: worker))
        XCTAssertEqual(health["supports_cancel"] as? Bool, true)
        XCTAssertTrue((health["supported_steps"] as? [String])?.contains("yolo") == true)
        let catalog = try XCTUnwrap(health["yolo_models"] as? [[String: Any]])
        XCTAssertEqual(catalog.count, 3)
        XCTAssertTrue(catalog.allSatisfy { $0["installed"] as? Bool == true && $0["coreml_verified"] as? Bool == false })
        let id = UUID()
        let response = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "image/png"],
            body: png, query: ["model_role": "plate_full3", "job_id": id.uuidString]), worker: worker)
        XCTAssertEqual(response.status, 200)
        let body = try json(response)
        XCTAssertEqual(body["job_id"] as? String, id.uuidString)
        XCTAssertEqual(body["model_role"] as? String, "plate_full3")
        XCTAssertEqual(body["coreml_verified"] as? Bool, false)
        let detections = try XCTUnwrap(body["detections"] as? [[String: Any]])
        XCTAssertEqual(detections.count, 1)
        XCTAssertEqual(detections[0]["label"] as? String, "plate")
        XCTAssertNotNil(detections[0]["bbox_norm"]); XCTAssertNotNil(detections[0]["bbox_px"])
        let timings = try XCTUnwrap(body["timings"] as? [String: Double])
        for key in ["decode_ms", "inference_ms", "postprocess_ms", "total_ms"] { XCTAssertGreaterThan(try XCTUnwrap(timings[key]), 0) }
        for (jobID, expected) in [(id, "already_finished"), (UUID(), "not_found")] {
            let canceled = try json(await PipelineRouter.route(HTTPRequest(method: "POST", path: "/jobs/\(jobID)/cancel", headers: [:], body: Data()), worker: worker))
            XCTAssertEqual(canceled["status"] as? String, expected)
            XCTAssertEqual(canceled["capacity_released"] as? Bool, true)
        }
        await runner.releaseActiveModel()
    }
    func testMissingYOLOFilesAreExplicitAndCatalogStaysResponsive() async throws {
        let runner = CoreMLRunner(directory: URL.temporaryDirectory.appending(path: UUID().uuidString), resources: resources)
        let catalog = await runner.modelCatalog()
        XCTAssertEqual(catalog.map(\.status), Array(repeating: "model_missing", count: 3))
        let worker = worker(runner)
        await worker.setAccepting(true)
        let response = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "image/png"], body: png, query: ["models": "plate_full3"]), worker: worker)
        XCTAssertEqual(response.status, 503)
        let active = await runner.activeModel
        XCTAssertNil(active)
    }
    func testYOLOJobCancellationKeepsFIFOReservedUntilInferenceExits() async throws {
        let inference = GatedYOLOInference(), worker = worker(inference)
        defer { Task { await inference.release() } }
        await worker.setAccepting(true)
        let firstID = UUID(), queuedID = UUID(), nextID = UUID()
        func submit(_ id: UUID) -> Task<HTTPResponse, Never> {
            Task { await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run",
                headers: ["content-type": "image/png"], body: png,
                query: ["models": "plate_full3", "job_id": id.uuidString]), worker: worker) }
        }
        func ready(_ predicate: () async -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !(await predicate()) {
                if ContinuousClock.now >= deadline { throw YOLOTestFailure.timeout }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let first = submit(firstID)
        try await ready { await inference.calls == 1 }
        let pending = submit(queuedID)
        try await ready { await worker.status(id: queuedID)?.state == .queued }
        let removed = await worker.cancelResult(id: queuedID)
        XCTAssertTrue(removed.capacityReleased)
        XCTAssertEqual(removed.status, "canceled")
        let queuedResponse = await pending.value
        XCTAssertEqual(queuedResponse.status, 409)
        let next = submit(nextID)
        try await ready { await worker.status(id: nextID)?.state == .queued }
        let active = try json(await PipelineRouter.route(HTTPRequest(method: "POST", path: "/jobs/\(firstID)/cancel", headers: [:], body: Data()), worker: worker))
        XCTAssertEqual(active["capacity_released"] as? Bool, false)
        let beforeExit = await inference.calls
        XCTAssertEqual(beforeExit, 1)
        let health = await PipelineRouter.route(HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data()), worker: worker)
        XCTAssertEqual(health.status, 200)
        await inference.release()
        let firstResponse = await first.value, nextResponse = await next.value
        XCTAssertEqual(firstResponse.status, 409)
        XCTAssertEqual(nextResponse.status, 200)
        let maximumConcurrent = await inference.maximumConcurrent
        XCTAssertEqual(maximumConcurrent, 1)
        let state = await worker.snapshot()
        XCTAssertEqual(state.cancelledJobs, 2)
        XCTAssertEqual(state.completedJobs, 1)
        XCTAssertEqual(state.failedJobs, 0)
        let drained = await worker.cancelResult(id: firstID)
        XCTAssertTrue(drained.capacityReleased)
        let estimate = try await worker.estimate(inputBytes: png.count, selection: PipelineSelection.parse(models: "plate_full3", steps: nil))
        XCTAssertEqual(estimate.samples, 1, "Canceled YOLO jobs must not update EMA")
    }
    func testMetadataLabelsMustAgreeAndUnverifiedStatusIsPreserved() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appending(path: "plate_full3")
        try FileManager.default.copyItem(at: fixtures().appending(path: "plate_full3"), to: destination)
        let metadata = try YOLOMetadata.read(directory: root, role: "plate_full3")
        XCTAssertFalse(metadata.coremlVerified)
        XCTAssertEqual(metadata.status, "unverified_simulation_passed")
        try Data("[\"wrong\"]".utf8).write(to: destination.appending(path: "labels.json"))
        XCTAssertThrowsError(try YOLOMetadata.read(directory: root, role: "plate_full3"))
    }
}

private enum YOLOTestFailure: Error { case timeout }

/// Models a synchronous native prediction: cancel is observed only after exit.
private actor GatedYOLOInference: ImageInference {
    var activeModel: String? { nil }
    private(set) var calls = 0
    private(set) var maximumConcurrent = 0
    private var concurrent = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    func releaseActiveModel() async {}
    func release() { released = true; gate?.resume(); gate = nil }
    func run(imageData: Data, metadata: ImageMetadata, selection: PipelineSelection) async throws -> InferenceResult {
        concurrent += 1; calls += 1
        maximumConcurrent = max(maximumConcurrent, concurrent)
        defer { concurrent -= 1 }
        if !released { await withCheckedContinuation { gate = $0 } }
        try Task.checkCancellation()
        return InferenceResult(executedModels: selection.models, detections: [], modelRole: "plate_full3", coremlVerified: false)
    }
}
