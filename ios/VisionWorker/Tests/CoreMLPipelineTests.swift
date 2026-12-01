import XCTest
@testable import VisionWorker

@MainActor
final class CoreMLPipelineTests: XCTestCase {
    private let resources: @Sendable () -> ResourceSample = { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) }
    // Valid RGB PNG, including IDAT CRC; metadata-only fixtures need not decode,
    // but these tests exercise ImageIO's actual pixel provider.
    private var png: Data { Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC")! }
    private func wasm() -> MetadataWasmRuntime {
        let missing = URL.temporaryDirectory.appending(path: UUID().uuidString)
        return MetadataWasmRuntime(localModule: missing, bundledModule: nil, localAnalysisModule: missing, bundledAnalysisModule: nil)
    }
    private func fixtureDirectory() throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Fixtures", withExtension: nil))
    }

    nonisolated func testSelectionAliasesAndRestrictions() throws {
        XCTAssertEqual(try PipelineSelection.parse(models: nil, steps: nil), .metadata)
        XCTAssertEqual(try PipelineSelection.parse(models: "siglip,dino,ccip,tagger", steps: nil).steps, ["siglip", "dino", "ccip", "tags", "rating"])
        XCTAssertEqual(try PipelineSelection.parse(models: "tagger", steps: "rating").steps, ["rating"])
        XCTAssertEqual(try PipelineSelection.parse(models: "danbooru", steps: "tagging").models, ["danbooru"])
        for value in ["qwen", "reranker", "", "siglip,bogus"] {
            XCTAssertThrowsError(try PipelineSelection.parse(models: value, steps: nil))
        }
        XCTAssertThrowsError(try PipelineSelection.parse(models: "siglip", steps: "dino"))
    }
    nonisolated func testHTTPQueryPreservedAndDuplicatesRejected() throws {
        var parser = HTTPRequestParser()
        let request = try XCTUnwrap(parser.append(Data("POST /pipelines/run?models=siglip%2Ctagger&steps=siglip%2Crating HTTP/1.1\r\nContent-Length: 1\r\n\r\na".utf8)))
        XCTAssertEqual(request.path, "/pipelines/run")
        XCTAssertEqual(request.query["models"], "siglip,tagger")
        XCTAssertEqual(request.query["steps"], "siglip,rating")
        var duplicate = HTTPRequestParser()
        XCTAssertThrowsError(try duplicate.append(Data("GET /health?steps=dino&steps=ccip HTTP/1.1\r\n\r\n".utf8)))
    }
    nonisolated func testEmbeddingAndTaggerContract() throws {
        let vector = try InferencePostprocessing.embedding([Float](repeating: 2, count: 768))
        XCTAssertEqual(vector.reduce(Float(0)) { $0 + $1 * $1 }, 1, accuracy: 0.00001)
        XCTAssertThrowsError(try InferencePostprocessing.embedding([0, 1]))
        XCTAssertThrowsError(try InferencePostprocessing.embedding([Float](repeating: 0, count: 768)))
        let labels = [ModelManifest.Label(name: "general", category: 9), .init(name: "a_b", category: 0),
                      .init(name: "character", category: 4), .init(name: "artist", category: 1)]
        let (tags, ratings) = try InferencePostprocessing.tagging([0.8, 0.4, 0.84, 0.4], labels: labels)
        XCTAssertEqual(tags.map(\.name), ["a_b", "artist"])
        XCTAssertEqual(tags.map(\.kind), ["general", "artist"])
        XCTAssertEqual(tags.first?.source, "danbooru")
        XCTAssertEqual(ratings.first?.name, "general")
        XCTAssertThrowsError(try InferencePostprocessing.tagging([.nan], labels: labels))
    }
    nonisolated func testUnverifiedManifestIsRejected() throws {
        let unverified = ModelManifest(schema: 1, role: "siglip", modelID: "siglip-base-patch16-224",
                                       input: "image_tensor", output: "result", size: 224, labels: nil, parityCosine: nil)
        XCTAssertThrowsError(try unverified.validate(role: "siglip"))
        let wrongSize = ModelManifest(schema: 1, role: "dino", modelID: "dinov2-base",
                                     input: "image_tensor", output: "result", size: 224, labels: nil, parityCosine: 1)
        XCTAssertThrowsError(try wrongSize.validate(role: "dino"))
    }

    func testMissingModelKeepsMetadataAndNextJobSucceeds() async throws {
        let runner = CoreMLRunner(directory: URL.temporaryDirectory.appending(path: UUID().uuidString), resources: resources)
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let worker = WorkerService(pipeline: ImageIOPipeline(wasm: wasm(), inference: runner), cache: runner,
                                   estimator: DurationEstimator(file: file), sampleResources: resources)
        await worker.setAccepting(true)
        let rejected = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "image/png"], body: png, query: ["models": "siglip"]), worker: worker)
        XCTAssertEqual(rejected.status, 503)
        XCTAssertTrue(String(decoding: rejected.body, as: UTF8.self).contains("model_missing"))
        _ = try await worker.run(imageData: png)
        let state = await worker.snapshot()
        XCTAssertEqual(state.failedJobs, 1)
        XCTAssertEqual(state.completedJobs, 1)
        XCTAssertEqual(state.state, .idle)
        XCTAssertEqual(state.recentAccesses.first?.image?.width, 1)
        XCTAssertEqual(state.recentAccesses.first?.request?.steps, ["siglip"])
        XCTAssertEqual(state.recentAccesses.first?.result, "model_missing")
        XCTAssertEqual(state.latencySamples, 1)
        XCTAssertNotNil(state.avgMS)
    }
    func testRealCoreMLPredictionMetadataMetricsAndHUD() async throws {
        let runner = CoreMLRunner(directory: try fixtureDirectory(), resources: resources)
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let worker = WorkerService(pipeline: ImageIOPipeline(wasm: wasm(), inference: runner), cache: runner,
                                   estimator: DurationEstimator(file: file), sampleResources: resources)
        await worker.setAccepting(true)
        let result = try await worker.run(imageData: png, contentType: "image/png", selection: PipelineSelection.parse(models: "siglip", steps: nil))
        XCTAssertEqual(result.embeddings["siglip"]?.vector.count, 768)
        XCTAssertEqual(result.embeddings["siglip"]?.model, "siglip-base-patch16-224")
        XCTAssertEqual(result.executedModels, ["siglip"])
        XCTAssertEqual(result.image.inputBytes, png.count)
        XCTAssertGreaterThan(result.metrics.inferMS, 0)
        XCTAssertGreaterThan(result.metrics.loadMS, 0)
        let selection = try PipelineSelection.parse(models: "siglip", steps: nil)
        let calibrated = await worker.estimate(inputBytes: png.count, selection: selection)
        let metadataOnly = await worker.estimate(inputBytes: png.count)
        XCTAssertEqual(calibrated.samples, 1)
        XCTAssertEqual(calibrated.stages?.inferMS, result.metrics.inferMS)
        XCTAssertEqual(metadataOnly.samples, 0)
        let state = await worker.snapshot()
        XCTAssertEqual(state.activeModel, "siglip")
        XCTAssertEqual(state.recentAccesses.last?.inferMS, result.metrics.inferMS)
        XCTAssertEqual(state.recentAccesses.last?.queueWaitMS, result.metrics.queueWaitMS)
        XCTAssertEqual(state.recentAccesses.last?.cacheEvents?.first?.disposition, .loaded)
        XCTAssertEqual(state.recentAccesses.last?.executedModels, ["siglip"])
        let ui = OLEDUIInput(snapshot: state, ipv4: "192.168.1.2", port: 8085, listenerState: "ready")
        XCTAssertEqual(ui.activeModel, "siglip")
        XCTAssertEqual(ui.recentAccesses.last?.request?.steps, ["siglip"])
        XCTAssertNotNil(ui.avgMS)
        let wire = HTTPResponse.json(result)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: wire.body) as? [String: Any])
        XCTAssertNotNil(json["embeddings"])
        XCTAssertNotNil(json["executed_models"])
        await runner.releaseActiveModel()
        let active = await runner.activeModel
        XCTAssertNil(active)
    }
    func testMultipleModelsAndRatingOnlySelectionUseRealCoreML() async throws {
        let runner = CoreMLRunner(directory: try fixtureDirectory(), resources: resources)
        let pipeline = ImageIOPipeline(wasm: wasm(), inference: runner)
        let all = try await pipeline.execute(imageData: png, waitMS: nil,
            selection: PipelineSelection.parse(models: "siglip,dino,ccip,tagger", steps: nil))
        let inference = try XCTUnwrap(all.inference)
        XCTAssertEqual(Set(inference.embeddings.keys), Set(["siglip", "dino", "ccip"]))
        XCTAssertEqual(inference.executedModels, ["siglip", "dino", "ccip", "danbooru"])
        XCTAssertEqual(inference.tags?.count, 2)
        XCTAssertEqual(inference.ratings?.count, 4)
        let active = await runner.activeModel
        XCTAssertEqual(active, "danbooru")
        let ratingOnly = try await pipeline.execute(imageData: png, waitMS: nil,
            selection: PipelineSelection.parse(models: "tagger", steps: "rating"))
        XCTAssertNil(ratingOnly.inference?.tags)
        XCTAssertEqual(ratingOnly.inference?.ratings?.count, 4)
        await runner.releaseActiveModel()
    }

    func testExplicitCacheReuseSwitchAndMeasuredHistory() async throws {
        let runner = CoreMLRunner(directory: try fixtureDirectory(), resources: resources)
        let pipeline = ImageIOPipeline(wasm: wasm(), inference: runner)
        let selection = try PipelineSelection.parse(models: "siglip", steps: nil)
        let cold = try await pipeline.execute(imageData: png, waitMS: nil, selection: selection)
        let warm = try await pipeline.execute(imageData: png, waitMS: nil, selection: selection)
        XCTAssertEqual(cold.inference?.cacheEvents.first?.disposition, .loaded)
        XCTAssertEqual(warm.inference?.cacheEvents.first?.disposition, .reused)
        let switched = try await pipeline.execute(imageData: png, waitMS: nil,
            selection: PipelineSelection.parse(models: "ccip", steps: nil))
        XCTAssertEqual(switched.inference?.cacheEvents.first?.disposition, .switched)
        runner.reportActivity(.preparing, model: "ccip")
        let progress = await runner.observation
        XCTAssertEqual(progress.phase, .preparing)
        XCTAssertEqual(progress.activeModel, "ccip")
        XCTAssertEqual(progress.requestedModel, "ccip")
        XCTAssertEqual(progress.slotMetrics.coldLoads, 2)
        XCTAssertEqual(progress.slotMetrics.switches, 1)
        XCTAssertGreaterThan(progress.slotMetrics.lastColdLoadMS ?? 0, 0)
        await runner.releaseActiveModel()
    }

    func testMemoryPressureRejectsInferenceAndUnloadsSlot() async throws {
        let sample = CoreMLResourceProbe()
        let runner = CoreMLRunner(directory: try fixtureDirectory(), resources: { sample.read() })
        let pipeline = ImageIOPipeline(wasm: wasm(), inference: runner)
        let selection = try PipelineSelection.parse(models: "siglip", steps: nil)
        _ = try await pipeline.execute(imageData: png, waitMS: nil, selection: selection)
        sample.conserve()
        do {
            _ = try await pipeline.execute(imageData: png, waitMS: nil, selection: selection)
            XCTFail("Pressure must reject the next inference")
        } catch let failure as PipelineExecutionFailure {
            XCTAssertEqual((failure.cause as? WorkerRejection)?.code, "conserving")
        }
        let active = await runner.activeModel
        XCTAssertNil(active)
    }

    func testImageIODecodesRGBWithoutChangingEncodedSamples() async throws {
        let directory = try fixtureDirectory()
        let bytes = try Data(contentsOf: directory.appending(path: "rgb.png"))
        let metadata = try await ImageIOPipeline(wasm: wasm()).execute(imageData: bytes).image
        let decoded = try ImagePreprocessor.decode(bytes, metadata: metadata, draftSize: nil)
        let expected = try JSONDecoder().decode([UInt8].self, from: Data(contentsOf: directory.appending(path: "rgb.json")))
        XCTAssertEqual(decoded.pixels, expected)
        XCTAssertEqual(decoded.width, 13)
        XCTAssertEqual(decoded.height, 7)
    }

    func testPillowLanczosPixelParity() throws {
        struct Case: Decodable { let width: Int; let height: Int; let outWidth: Int; let outHeight: Int; let pixels: [UInt8]; let expected: [UInt8] }
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: fixtureDirectory().appending(path: "resize.json")))
        for sample in cases {
            let resized = ImagePreprocessor.resize(RGBImage(width: sample.width, height: sample.height, pixels: sample.pixels), width: sample.outWidth, height: sample.outHeight)
            XCTAssertEqual(resized.pixels, sample.expected)
        }
    }
    nonisolated func testOrientationAndTensorLayout() {
        let image = RGBImage(width: 2, height: 1, pixels: [255, 0, 0, 0, 255, 0])
        let rotated = ImagePreprocessor.orient(image, orientation: 6)
        XCTAssertEqual(rotated.width, 1)
        XCTAssertEqual(rotated.height, 2)
        XCTAssertEqual(rotated.pixels, image.pixels)
        let rgb = RGBImage(width: 1, height: 1, pixels: [255, 128, 0])
        XCTAssertEqual(ImagePreprocessor.tensor(rgb, role: "danbooru", size: 1), [0, 128, 255])
        let tensor = ImagePreprocessor.tensor(rgb, role: "siglip", size: 1)
        XCTAssertEqual(tensor[0], 1)
        XCTAssertEqual(tensor[2], -1)
    }
}

private final class CoreMLResourceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var low = false
    func conserve() { lock.withLock { low = true } }
    func read() -> ResourceSample {
        lock.withLock { ResourceSample(thermal: low ? .serious : .nominal, availableMemoryBytes: 2_000_000_000) }
    }
}
