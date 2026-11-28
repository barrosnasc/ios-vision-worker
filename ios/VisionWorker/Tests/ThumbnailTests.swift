import XCTest
import CoreGraphics
import ImageIO
@testable import VisionWorker

@MainActor
final class ThumbnailTests: XCTestCase {
    private let resources: @Sendable () -> ResourceSample = { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) }
    private func wasm() -> MetadataWasmRuntime {
        let missing = URL.temporaryDirectory.appending(path: UUID().uuidString)
        return MetadataWasmRuntime(localModule: missing, bundledModule: nil, localAnalysisModule: missing, bundledAnalysisModule: nil)
    }
    private func runner() throws -> CoreMLRunner {
        CoreMLRunner(directory: try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Fixtures", withExtension: nil)), resources: resources)
    }
    private func fixture(width: Int = 40, height: Int = 30, orientation: Int = 1, jpeg: Bool = false) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.6, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.9, green: 0.1, blue: 0.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data as CFMutableData, (jpeg ? "public.jpeg" : "public.tiff") as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
    private func bundledEncoder() async throws -> JXLThumbnailRenderer {
        let renderer = JXLThumbnailRenderer(allowNative: false)
        let available = await renderer.isAvailable()
        XCTAssertTrue(available, "Bundled Rust encoder must work without ImageIO write support")
        return renderer
    }
    private func decoded(_ result: ThumbnailResult) throws -> CGImage {
        let bytes = try XCTUnwrap(Data(base64Encoded: result.dataBase64))
        XCTAssertEqual(result.format, "jxl")
        XCTAssertEqual(result.mimeType, "image/jxl")
        XCTAssertEqual(result.byteSize, bytes.count)
        XCTAssertTrue(JXLThumbnailRenderer.hasJXLSignature(bytes))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg-xl")
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, result.width)
        XCTAssertEqual(image.height, result.height)
        return image
    }

    nonisolated func testStatelessSelectionNeverBecomesAModel() throws {
        for steps in ["thumbnail", "dino,thumbnail", "ccip,thumbnail", "tagger,thumbnail"] {
            let selection = try PipelineSelection.parse(models: nil, steps: steps)
            XCTAssertTrue(selection.includesThumbnail)
            XCTAssertFalse(selection.models.contains("thumbnail"))
            XCTAssertFalse(selection.modelSelection.steps.contains("thumbnail"))
        }
        XCTAssertEqual(try PipelineSelection.parse(models: "dino", steps: "dino,thumbnail").models, ["dino"])
        XCTAssertEqual(try PipelineSelection.parse(models: "dino", steps: "thumbnail").models, [])
        for options in [ThumbnailOptions(maxSize: 0), .init(maxSize: 4097), .init(quality: -0.01), .init(quality: 1.01), .init(quality: .nan)] {
            XCTAssertThrowsError(try options.validate())
        }
        XCTAssertFalse(JXLThumbnailRenderer.hasJXLSignature(Data([0xff, 0xd8, 0xff])))
        XCTAssertTrue(JXLThumbnailRenderer.hasJXLSignature(Data([0xff, 0x0a])))
    }

    func testRustThumbnailAlonePreservesLoadedSlotAndPublishesTelemetry() async throws {
        let renderer = try await bundledEncoder()
        let runner = try runner()
        let bytes = try fixture()
        let pipeline = ImageIOPipeline(wasm: wasm(), inference: runner, thumbnails: renderer)
        _ = try await pipeline.execute(imageData: bytes, waitMS: nil, selection: PipelineSelection.parse(models: "dino", steps: nil))
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let worker = WorkerService(pipeline: pipeline, cache: runner, estimator: DurationEstimator(file: file), sampleResources: resources)
        await worker.setAccepting(true)
        let response = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "image/tiff"],
            body: bytes, query: ["steps": "thumbnail"]), worker: worker)
        XCTAssertEqual(response.status, 200)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let thumbnailJSON = try JSONSerialization.data(withJSONObject: XCTUnwrap(wire["thumbnail"]))
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        _ = try decoded(decoder.decode(ThumbnailResult.self, from: thumbnailJSON))
        let state = await worker.snapshot()
        XCTAssertEqual(state.activeModel, "dino")
        XCTAssertEqual(state.thumbnailsGenerated, 1)
        XCTAssertEqual(state.completedJobs, 1)
        XCTAssertEqual(state.recentAccesses.last?.executedModels, [])
        XCTAssertEqual(state.recentAccesses.last?.loadMS, 0)
        XCTAssertEqual(state.recentAccesses.last?.inferMS, 0)
        XCTAssertGreaterThan(try XCTUnwrap(state.recentAccesses.last?.thumbnailMS), 0)
        XCTAssertEqual(state.recentAccesses.last?.cacheEvents?.count, 0)
        XCTAssertTrue(state.supportedSteps.contains("thumbnail"))
        XCTAssertNotNil((wire["timings"] as? [String: Any])?["thumbnail_ms"])
        let ui = OLEDUIInput(snapshot: state, ipv4: "192.0.2.1", port: 8085, listenerState: "ready")
        XCTAssertEqual(ui.thumbnailsGenerated, 1)
        XCTAssertEqual(ui.activeModel, "dino")
        let text = HUDPresentation.layout(ui).sections?.flatMap(\.rows).map(\.label).joined() ?? ""
        XCTAssertTrue(text.contains("JXL"))
        await runner.releaseActiveModel()
    }

    func testRustCombinedDinoAndCCIPReuseOneDecodeAndKeepRealModel() async throws {
        let renderer = try await bundledEncoder()
        let runner = try runner()
        let bytes = try fixture(width: 800, height: 600)
        let pipeline = ImageIOPipeline(wasm: wasm(), inference: runner, thumbnails: renderer)
        for role in ["dino", "ccip"] {
            let output = try await pipeline.execute(imageData: bytes, waitMS: nil,
                selection: PipelineSelection.parse(models: nil, steps: role + ",thumbnail"))
            XCTAssertEqual(output.imageDecodeCount, 1)
            XCTAssertEqual(output.inference?.executedModels, [role])
            XCTAssertEqual(output.inference?.embeddings[role]?.vector.count, 768)
            let active = await runner.activeModel
            XCTAssertEqual(active, role)
            let image = try decoded(XCTUnwrap(output.thumbnail))
            XCTAssertEqual(image.width, 512)
            XCTAssertEqual(image.height, 384)
            XCTAssertGreaterThan(output.thumbnailMS, 0)
        }
        await runner.releaseActiveModel()
    }

    func testRustCombinedTaggerSharesJPEGDraftWhenSufficient() async throws {
        let renderer = try await bundledEncoder()
        let runner = try runner()
        let pipeline = ImageIOPipeline(wasm: wasm(), inference: runner, thumbnails: renderer)
        var selection = try PipelineSelection.parse(models: nil, steps: "tagger,thumbnail")
        selection.thumbnailOptions.maxSize = 300
        let bytes = try fixture(width: 1024, height: 1024, jpeg: true)
        let shared = try await pipeline.execute(imageData: bytes, waitMS: nil, selection: selection)
        XCTAssertEqual(shared.imageDecodeCount, 1)
        XCTAssertEqual(shared.thumbnail?.width, 300)
        selection.thumbnailOptions.maxSize = 800
        let larger = try await pipeline.execute(imageData: bytes, waitMS: nil, selection: selection)
        XCTAssertEqual(larger.imageDecodeCount, 2) // explicit JPEG draft exception
        XCTAssertEqual(larger.thumbnail?.width, 800)
        let active = await runner.activeModel
        XCTAssertEqual(active, "danbooru")
        await runner.releaseActiveModel()
    }

    func testRustQualityRangeRoundtripsDimensionsAndNeverReturnsUnavailable() async throws {
        let renderer = try await bundledEncoder()
        let pipeline = ImageIOPipeline(wasm: wasm(), thumbnails: renderer)
        let bytes = try fixture(width: 17, height: 9)
        let original = try await Task.detached(priority: .utility) {
            try ImagePreprocessor.decode(bytes, metadata: ImageMetadata(width: 17, height: 9, format: "public.tiff", frameCount: 1), draftSize: nil)
        }.value
        var selection = try PipelineSelection.parse(models: nil, steps: "thumbnail")
        for quality in [0.0, 0.1, 0.8, 0.99, 1.0] {
            selection.thumbnailOptions.quality = quality
            let output = try await pipeline.execute(imageData: bytes, waitMS: nil, selection: selection)
            let image = try decoded(XCTUnwrap(output.thumbnail))
            XCTAssertEqual(image.width, 17)
            XCTAssertEqual(image.height, 9)
            let encoded = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(output.thumbnail).dataBase64))
            let actual = try await Task.detached(priority: .utility) {
                try ImagePreprocessor.decode(encoded, metadata: ImageMetadata(width: 17, height: 9, format: "public.jpeg-xl", frameCount: 1), draftSize: nil)
            }.value
            if quality >= 0.99 {
                XCTAssertEqual(actual.pixels, original.pixels, "Explicit lossless RGB order/orientation")
            }
        }
        let tiny = try await pipeline.execute(imageData: fixture(width: 1, height: 1), waitMS: nil, selection: selection)
        let image = try decoded(XCTUnwrap(tiny.thumbnail))
        XCTAssertEqual(image.width, 1)
        XCTAssertEqual(image.height, 1)
    }

    func testQ80Textured360ThumbnailIsCompactAndDecodesWithImageIO() async throws {
        // The same deterministic texture as the independent Rust decoder test.
        var seed: UInt32 = 42
        var pixels = [UInt8]()
        pixels.reserveCapacity(360 * 360 * 3)
        for y in 0..<360 {
            for x in 0..<360 {
                for c in 0..<3 {
                    seed = seed &* 1664525 &+ 1013904223
                    let grain = Int((seed >> 24) % 31) - 15
                    let base = 50 + (x * (c + 1) + y * (3 - c)) / 4 % 156
                    pixels.append(UInt8(clamping: base + grain))
                }
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(width: 360, height: 360, bitsPerComponent: 8, bitsPerPixel: 24,
            bytesPerRow: 360 * 3, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let input = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(input as CFMutableData, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        // Default production renderer, so a future native preference cannot
        // silently bypass the controlled distance/effort in the Rust encoder.
        let pipeline = ImageIOPipeline(wasm: wasm())
        var selection = try PipelineSelection.parse(models: nil, steps: "thumbnail")
        selection.thumbnailOptions = ThumbnailOptions(maxSize: 360, quality: 0.8)
        let output = try await pipeline.execute(imageData: input as Data, waitMS: nil, selection: selection)
        let thumbnail = try XCTUnwrap(output.thumbnail)
        let decodedImage = try decoded(thumbnail)
        XCTAssertEqual(decodedImage.width, 360)
        XCTAssertEqual(decodedImage.height, 360)
        XCTAssertLessThan(thumbnail.byteSize, 35_000)
        XCTAssertGreaterThan(output.thumbnailMS, 0)
        selection.thumbnailOptions.quality = 1.0
        let lossless = try await pipeline.execute(imageData: input as Data, waitMS: nil, selection: selection)
        XCTAssertLessThan(thumbnail.byteSize * 3, try XCTUnwrap(lossless.thumbnail).byteSize)
    }

    func testCancellationAfterAnalysisPreservesMetadataAndSkipsThumbnail() async throws {
        let analysis = CancellationAnalysisGate()
        let cache = ThumbnailCacheProbe()
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let worker = WorkerService(pipeline: ImageIOPipeline(wasm: analysis, thumbnails: UnavailableThumbnailRenderer()),
            cache: cache, estimator: DurationEstimator(file: file), sampleResources: resources)
        await worker.setAccepting(true)
        let bytes = try fixture(width: 40, height: 30), id = UUID()
        let request = Task {
            await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run",
                headers: ["content-type": "image/tiff"], body: bytes,
                query: ["job_id": id.uuidString, "steps": "thumbnail"]), worker: worker)
        }
        for _ in 0..<400 {
            let hasStarted = await analysis.started
            if hasStarted { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let started = await analysis.started
        XCTAssertTrue(started)
        guard started else {
            request.cancel()
            await analysis.release()
            throw CancellationError()
        }
        let cancellation = await worker.cancelResult(id: id)
        XCTAssertEqual(cancellation.status, "canceled")
        await analysis.release()
        let response = await request.value
        XCTAssertEqual(response.status, 409)
        let snapshot = await worker.snapshot()
        let trace = try XCTUnwrap(snapshot.recentAccesses.last)
        XCTAssertEqual(trace.state, .cancelled)
        XCTAssertEqual(trace.width, 40)
        XCTAssertEqual(trace.height, 30)
        XCTAssertEqual(trace.wasmModules, ["analyze.wasm"])
        XCTAssertEqual(snapshot.activeModel, "dino")
        XCTAssertEqual(snapshot.thumbnailsGenerated, 0)
        XCTAssertEqual(snapshot.completedJobs, 0)
        XCTAssertEqual(snapshot.failedJobs, 0)
        let releases = await cache.releaseCount
        XCTAssertEqual(releases, 0)
    }

    func testCancelledGCDThumbnailSkipsDecodeAndFreesItsQueuedWork() async throws {
        let queue = DispatchQueue(label: "test.thumbnail.cancel")
        let renderer = JXLThumbnailRenderer(queue: queue)
        let available = await renderer.isAvailable()
        XCTAssertTrue(available)
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume(); hold.wait() }
        }
        let request = RequestImage(data: Data("must never decode".utf8),
            metadata: ImageMetadata(width: 8, height: 8, format: "test", frameCount: 1))
        let task = Task { try await renderer.render(request, options: ThumbnailOptions()) }
        // The queue is held so cancellation lands before decode, independent of
        // codec speed. No main-thread blocking or large image timing assumption.
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        hold.signal()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError { }
        catch { XCTFail("Decode/encode must not start after cancel: \(error)") }
        XCTAssertEqual(request.decodeCount, 0)
        let valid = try fixture(width: 8, height: 8)
        let pipeline = ImageIOPipeline(wasm: wasm(), thumbnails: renderer)
        let next = try await pipeline.execute(imageData: valid, waitMS: nil,
            selection: PipelineSelection.parse(models: nil, steps: "thumbnail"))
        _ = try decoded(XCTUnwrap(next.thumbnail))
    }

    func testCancellationBeforeOrDuringNativeEncodeNeverStartsRustFallback() async throws {
        let bytes = try fixture(width: 8, height: 8)
        try await Task.detached(priority: .utility) {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            for before in [true, false] {
                let cancellation = PipelineCancellation()
                if before { cancellation.cancel() }
                do {
                    _ = try JXLThumbnailRenderer.encodeWithFallback(image, quality: 0.8, native: {
                        if before { XCTFail("Pre-cancelled encode must never execute") }
                        cancellation.cancel()
                        throw InferenceError(code: "jxl_encoding_failed", message: "native stopped")
                    }, cancellation: cancellation)
                    XCTFail("Must propagate cancellation instead of encoding fallback")
                } catch is CancellationError { }
            }
        }.value
    }

    func testNativeFinalizationFailureFallsBackToRustInsteadOfUnavailable() async throws {
        let bytes = try fixture(width: 17, height: 9)
        let encoded = try await Task.detached(priority: .utility) {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let (result, nativeFailed) = try JXLThumbnailRenderer.encodeWithFallback(image, quality: 0.82) {
                throw InferenceError(code: "jxl_encoding_failed", message: "Injected native finalize failure")
            }
            XCTAssertTrue(nativeFailed)
            return result
        }.value
        XCTAssertTrue(JXLThumbnailRenderer.hasJXLSignature(encoded))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 17)
        XCTAssertEqual(image.height, 9)
    }

    func testResizeWithoutEncoderNoUpscaleAspectRatioAndAllEXIFOrientations() async throws {
        for (width, height, limit, expectedW, expectedH) in [(40, 30, 512, 40, 30), (800, 600, 512, 512, 384)] {
            for orientation in 1...8 {
                let bytes = try fixture(width: width, height: height, orientation: orientation)
                let metadata = try await ImageIOPipeline(wasm: wasm()).execute(imageData: bytes).image
                XCTAssertEqual(metadata.orientation, orientation)
                let dimensions = try await Task.detached(priority: .utility) {
                    let request = RequestImage(data: bytes, metadata: metadata)
                    let thumb = try request.thumbnail(maxSize: limit)
                    let shared = RequestImage(data: bytes, metadata: metadata)
                    _ = try shared.decoded(draftSize: nil)
                    let reused = try shared.thumbnail(maxSize: limit)
                    if width == 40 {
                        func rgb(_ image: CGImage) -> [UInt8] {
                            guard let data = image.dataProvider?.data, let pixels = CFDataGetBytePtr(data) else { return [] }
                            return (0..<image.height).flatMap { y in (0..<image.width).flatMap { x in
                                Array(UnsafeBufferPointer(start: pixels + y * image.bytesPerRow + x * 4, count: 3))
                            }}
                        }
                        // Compare every EXIF mirror/rotation with ImageIO's own
                        // transformed thumbnail, independent of the JXL encoder.
                        XCTAssertEqual(rgb(thumb), rgb(reused), "EXIF \(orientation)")
                    }
                    return [thumb.width, thumb.height, reused.width, reused.height, shared.decodeCount]
                }.value
                let swap = orientation >= 5
                XCTAssertEqual(dimensions, [swap ? expectedH : expectedW, swap ? expectedW : expectedH,
                                            swap ? expectedH : expectedW, swap ? expectedW : expectedH, 1])
            }
        }
    }

    func testUnavailableEncoderAndCorruptInputAreExplicitAndNeverEvictSlot() async throws {
        let runner = try runner()
        let bytes = try fixture()
        let pipeline = ImageIOPipeline(wasm: wasm(), inference: runner, thumbnails: UnavailableThumbnailRenderer())
        _ = try await pipeline.execute(imageData: bytes, waitMS: nil, selection: PipelineSelection.parse(models: "dino", steps: nil))
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let worker = WorkerService(pipeline: pipeline, cache: runner, estimator: DurationEstimator(file: file), sampleResources: resources)
        await worker.setAccepting(true)
        for (data, expected, code) in [(bytes, 501, "jxl_encoder_unavailable"), (Data("corrupt".utf8), 422, "invalid_image")] {
            let response = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run",
                headers: ["content-type": "image/tiff"], body: data, query: ["steps": "thumbnail"]), worker: worker)
            XCTAssertEqual(response.status, expected)
            XCTAssertTrue(String(decoding: response.body, as: UTF8.self).contains(code))
        }
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.activeModel, "dino")
        XCTAssertFalse(snapshot.supportedSteps.contains("thumbnail"))
        XCTAssertEqual(snapshot.thumbnailsGenerated, 0)
        XCTAssertEqual(snapshot.failedJobs, 2)
        XCTAssertEqual(snapshot.latencySamples, 0)
        let estimate = try await worker.estimate(inputBytes: bytes.count, selection: PipelineSelection.parse(models: nil, steps: "thumbnail"))
        XCTAssertEqual(estimate.samples, 0)
        await runner.releaseActiveModel()
    }

    func testJSONAndMultipartRouteToStatelessStepWithoutModelCacheAccess() async throws {
        let bytes = try fixture()
        let cache = ThumbnailCacheProbe()
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let worker = WorkerService(pipeline: ImageIOPipeline(wasm: wasm(), thumbnails: UnavailableThumbnailRenderer()),
            cache: cache, estimator: DurationEstimator(file: file), sampleResources: resources)
        await worker.setAccepting(true)
        let json = try JSONSerialization.data(withJSONObject: ["image_base64": bytes.base64EncodedString(), "steps": ["thumbnail"],
            "thumb_max_size": 256, "thumb_quality": 0.7])
        var multipart = Data("--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"f.tiff\"\r\nContent-Type: image/tiff\r\n\r\n".utf8)
        multipart.append(bytes)
        multipart.append(Data("\r\n--b\r\nContent-Disposition: form-data; name=\"steps\"\r\n\r\nthumbnail\r\n--b--\r\n".utf8))
        for (body, contentType) in [(json, "application/json"), (multipart, "multipart/form-data; boundary=b")] {
            let response = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run",
                headers: ["content-type": contentType], body: body), worker: worker)
            XCTAssertEqual(response.status, 501)
        }
        let state = await worker.snapshot()
        XCTAssertEqual(state.activeModel, "dino")
        XCTAssertEqual(state.recentAccesses.map { $0.request?.mode }, ["stateless", "stateless"])
        XCTAssertEqual(state.recentAccesses.first?.request?.thumbMaxSize, 256)
        let releases = await cache.releaseCount
        XCTAssertEqual(releases, 0)
    }

    func testColorConversionNormalizesGrayscaleCMYKAnd16BitImages() async throws {
        try await Task.detached(priority: .utility) {
            let samples: [(CGColorSpace, Int, CGImageAlphaInfo, [UInt8])] = [
                (CGColorSpaceCreateDeviceGray(), 8, .none, [128]),
                (CGColorSpaceCreateDeviceCMYK(), 8, .none, [0, 128, 128, 0]),
                (CGColorSpace(name: CGColorSpace.sRGB)!, 16, .noneSkipLast, [255, 255, 0, 0, 0, 0, 255, 255])
            ]
            for (space, depth, alpha, pixels) in samples {
                let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
                let source = try XCTUnwrap(CGImage(width: 1, height: 1, bitsPerComponent: depth, bitsPerPixel: pixels.count * 8,
                    bytesPerRow: pixels.count, space: space, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
                let normalized = try JXLThumbnailRenderer.srgb(source, orientation: 1, maxSize: 512)
                XCTAssertEqual(normalized.width, 1)
                XCTAssertEqual(normalized.height, 1)
                XCTAssertEqual(normalized.bitsPerComponent, 8)
                XCTAssertEqual(normalized.colorSpace?.model, .rgb)
                XCTAssertEqual(normalized.colorSpace?.name as String?, CGColorSpace.sRGB as String)
            }
        }.value
    }

    func testPostInferenceEncodingFailureRetainsSlotAndPartialMeasurements() async throws {
        let runner = try runner()
        let pipeline = ImageIOPipeline(wasm: wasm(), inference: runner, thumbnails: FailingThumbnailRenderer())
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let worker = WorkerService(pipeline: pipeline, cache: runner, estimator: DurationEstimator(file: file), sampleResources: resources)
        await worker.setAccepting(true)
        let response = await PipelineRouter.route(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "image/tiff"], body: try fixture(), query: ["steps": "dino,thumbnail"]), worker: worker)
        XCTAssertEqual(response.status, 422)
        XCTAssertTrue(String(decoding: response.body, as: UTF8.self).contains("jxl_encoding_failed"))
        let state = await worker.snapshot()
        XCTAssertEqual(state.activeModel, "dino")
        XCTAssertEqual(state.failedJobs, 1)
        XCTAssertEqual(state.thumbnailsGenerated, 0)
        XCTAssertEqual(state.recentAccesses.last?.executedModels, ["dino"])
        XCTAssertGreaterThan(try XCTUnwrap(state.recentAccesses.last?.inferMS), 0)
        XCTAssertGreaterThan(try XCTUnwrap(state.recentAccesses.last?.thumbnailMS), 0)
        XCTAssertEqual(state.recentAccesses.last?.result, "jxl_encoding_failed")
        await runner.releaseActiveModel()
    }

    nonisolated func testTruncatedPixelDataCannotProduceAThumbnail() throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC")!
        let image = RequestImage(data: Data(png.prefix(40)), metadata: ImageMetadata(width: 1, height: 1, format: "public.png", frameCount: 1))
        XCTAssertThrowsError(try image.thumbnail(maxSize: 512)) { error in
            guard case PipelineError.invalidImage = error else { return XCTFail("Expected invalid_image") }
        }
    }

    func testHealthAdvertisesThumbnailWithoutNativeEncoder() async throws {
        let renderer = JXLThumbnailRenderer(allowNative: false)
        let worker = WorkerService(pipeline: ImageIOPipeline(wasm: wasm(), thumbnails: renderer), sampleResources: resources)
        let available = await renderer.isAvailable()
        XCTAssertTrue(available)
        let response = await PipelineRouter.route(HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data()), worker: worker)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual((json["supported_steps"] as? [String])?.contains("thumbnail"), available)
    }
}

private struct UnavailableThumbnailRenderer: ThumbnailRendering {
    func isAvailable() async -> Bool { false }
    func render(_ image: RequestImage, options: ThumbnailOptions) async throws -> ThumbnailResult {
        XCTFail("Unavailable encoder must be rejected before rendering")
        throw InferenceError(code: "jxl_encoder_unavailable", message: "test", status: 501)
    }
}

private struct FailingThumbnailRenderer: ThumbnailRendering {
    func isAvailable() async -> Bool { true }
    func render(_ image: RequestImage, options: ThumbnailOptions) async throws -> ThumbnailResult {
        throw InferenceError(code: "jxl_encoding_failed", message: "Injected finalization failure")
    }
}

private actor ThumbnailCacheProbe: ModelCache {
    var activeModel: String? { "dino" }
    private(set) var releaseCount = 0
    func releaseActiveModel() { releaseCount += 1 }
}

private actor CancellationAnalysisGate: WasmRuntime {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var started = false
    func processMetadata(_ metadata: ImageMetadata, waitMS: UInt32?) async throws -> WasmStepResult {
        started = true
        if !released { await withCheckedContinuation { continuation = $0 } }
        return WasmStepResult(engine: "test", status: "analyzed", modules: ["analyze.wasm"])
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
