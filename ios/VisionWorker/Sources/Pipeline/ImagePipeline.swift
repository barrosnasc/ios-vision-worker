import Foundation
import ImageIO
import CoreGraphics

struct WasmPluginOutput: Codable, Sendable {
    let step: String
    let module: String
    let outputBase64: String
    enum CodingKeys: String, CodingKey { case step, module, outputBase64 = "output_base64" }
}

private final class VisionInferenceTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var models: [String] = []
    private var summary = InferenceSummary()
    func record(models: [String], summary: InferenceSummary) {
        lock.withLock {
            self.models += models
            self.summary.decodeMS += summary.decodeMS; self.summary.loadMS += summary.loadMS
            self.summary.inferMS += summary.inferMS; self.summary.cacheEvents += summary.cacheEvents
        }
    }
    func merge(into original: InferenceResult?) -> InferenceResult? {
        lock.withLock {
            guard !models.isEmpty || !summary.cacheEvents.isEmpty else { return original }
            var result = original ?? InferenceResult()
            result.executedModels += models; result.decodeMS += summary.decodeMS
            result.loadMS += summary.loadMS; result.inferMS += summary.inferMS; result.cacheEvents += summary.cacheEvents
            return result
        }
    }
}

struct ImageMetadata: Codable, Sendable {
    let width: Int
    let height: Int
    let format: String
    let frameCount: Int
    var orientation: Int = 1
    var inputBytes: Int = 0
    var hasAlpha: Bool? = nil
    var bitDepth: Int? = nil

    enum CodingKeys: String, CodingKey {
        case width, height, format, frameCount = "frame_count", orientation
        case inputBytes = "input_bytes", hasAlpha = "has_alpha", bitDepth = "bit_depth"
    }
}

struct PipelineExecutionFailure: Error {
    let cause: any Error
    let image: ImageMetadata
    let wasm: WasmStepResult
    var executedModels: [String] = []
    var inferenceSummary: InferenceSummary? = nil
    var metadataMS: Double? = nil
    var thumbnailMS: Double? = nil
}

struct PipelineOutput: Sendable {
    let image: ImageMetadata
    let metadataMS: Double
    var wasm: WasmStepResult
    var inference: InferenceResult? = nil
    var thumbnail: ThumbnailResult? = nil
    var thumbnailMS: Double = 0
    var imageDecodeCount: Int = 0
    var pluginOutputs: [WasmPluginOutput]? = nil
}

protocol ImagePipeline: Sendable {
    func supportedSteps() async -> [String]
    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput
    func execute(imageData: Data, waitMS: UInt32?, selection: PipelineSelection) async throws -> PipelineOutput
}

extension ImagePipeline {
    func supportedSteps() async -> [String] { [] }
    func execute(imageData: Data, waitMS: UInt32?, selection: PipelineSelection) async throws -> PipelineOutput {
        guard selection.isEmpty else { throw InferenceError(code: "inference_unavailable", message: "Pipeline sem runner Core ML.", status: 503) }
        return try await execute(imageData: imageData, waitMS: waitMS)
    }
    func execute(imageData: Data) async throws -> PipelineOutput {
        try await execute(imageData: imageData, waitMS: nil)
    }
}

enum PipelineError: Error {
    case invalidImage
}

struct ImageIOPipeline: ImagePipeline {
    private let queue = DispatchQueue(label: "br.com.visionworker.imageio", qos: .utility)
    let wasm: any WasmRuntime
    let inference: (any ImageInference)?
    let thumbnails: any ThumbnailRendering
    let registry: WasmModuleRegistry?
    let wasmDeadline: @Sendable () -> Date

    init(wasm: any WasmRuntime = MetadataWasmRuntime(), inference: (any ImageInference)? = nil,
         thumbnails: any ThumbnailRendering = JXLThumbnailRenderer(), registry: WasmModuleRegistry? = nil,
         wasmDeadline: @escaping @Sendable () -> Date = { Date().addingTimeInterval(10) }) {
        self.wasm = wasm; self.inference = inference; self.thumbnails = thumbnails; self.registry = registry; self.wasmDeadline = wasmDeadline
    }

    func supportedSteps() async -> [String] {
        var steps = inference == nil ? [] : ["siglip", "dino", "ccip", "tagger", "tags", "rating", "yolo", "yolo11"] + YOLOMetadata.roles
        if await thumbnails.isAvailable() { steps.append("thumbnail") }
        return steps
    }

    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        try await execute(imageData: imageData, waitMS: waitMS, selection: .metadata)
    }

    func execute(imageData: Data, waitMS: UInt32?, selection: PipelineSelection) async throws -> PipelineOutput {
        try Task.checkCancellation()
        inference?.reportActivity(.metadata, model: nil)
        defer { inference?.reportActivity(.idle, model: nil) }
        let (metadata, milliseconds): (ImageMetadata, Double) = try await withCheckedThrowingContinuation {
            continuation in
            queue.async {
                let result: Result<(ImageMetadata, Double), Error> = autoreleasepool {
                    let start = DispatchTime.now().uptimeNanoseconds
                    if selection.rawRGB {
                        guard imageData.count == 640 * 640 * 3 else { return .failure(PipelineError.invalidImage) }
                        return .success((ImageMetadata(width: 640, height: 640, format: "rgb888", frameCount: 1, inputBytes: imageData.count), 0))
                    }
                    guard
                        let source = CGImageSourceCreateWithData(
                            imageData as CFData,
                            [kCGImageSourceShouldCache: false] as CFDictionary
                        ),
                        CGImageSourceGetCount(source) > 0,
                        let type = CGImageSourceGetType(source),
                        let properties = CGImageSourceCopyPropertiesAtIndex(
                            source, 0, [kCGImageSourceShouldCache: false] as CFDictionary
                        ) as? [CFString: Any],
                        let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                        let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                        width > 0, height > 0
                    else { return .failure(PipelineError.invalidImage) }

                    let metadata = ImageMetadata(
                        width: width, height: height, format: type as String,
                        frameCount: CGImageSourceGetCount(source),
                        orientation: (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1,
                        inputBytes: imageData.count,
                        hasAlpha: (properties[kCGImagePropertyHasAlpha] as? NSNumber)?.boolValue,
                        bitDepth: (properties[kCGImagePropertyDepth] as? NSNumber)?.intValue
                    )
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    return .success((metadata, elapsed))
                }
                continuation.resume(with: result)
            }
        }
        try Task.checkCancellation()
        do {
            inference?.reportActivity(.analysis, model: nil)
            let wasmResult = try await wasm.processMetadata(metadata, waitMS: waitMS)
            var output = PipelineOutput(image: metadata, metadataMS: milliseconds, wasm: wasmResult)
            var thumbnailStart: UInt64?
            do {
                try Task.checkCancellation()
                if selection.preletterboxed, metadata.width != 640 || metadata.height != 640 || metadata.orientation != 1 {
                    throw StreamFailure(code: "invalid_letterbox_size")
                }
                let shared = RequestImage(data: imageData, metadata: metadata)
                if selection.includesThumbnail { try selection.thumbnailOptions.validate() }
                if selection.includesThumbnail, !(await thumbnails.isAvailable()) {
                    throw InferenceError(code: "jxl_encoder_unavailable", message: "Encoders JPEG XL indisponíveis; use fail-open local.", status: 501)
                }
                try Task.checkCancellation()
                if !selection.models.isEmpty {
                    guard let inference else { throw InferenceError(code: "inference_unavailable", message: "Runner Core ML ausente.", status: 503) }
                    output.inference = try await inference.run(imageData: imageData, metadata: metadata, selection: selection.modelSelection, shared: shared)
                }
                if !selection.wasmSteps.isEmpty {
                    guard let registry else { throw InferenceError(code: "unsupported_step", message: "Registro Wasm ausente.", status: 400) }
                    guard metadata.width > 0, metadata.height > 0, metadata.width <= 40_000_000 / metadata.height else {
                        throw InferenceError(code: "image_too_large", message: "Pipeline Wasm limitado a 40 megapixels.")
                    }
                    let visionTrace = VisionInferenceTrace()
                    defer { output.inference = visionTrace.merge(into: output.inference) }
                    let nativeImage: CGImage
                    if selection.rawRGB {
                        guard let provider = CGDataProvider(data: imageData as CFData),
                              let image = CGImage(width: metadata.width, height: metadata.height, bitsPerComponent: 8,
                                  bitsPerPixel: 24, bytesPerRow: metadata.width * 3, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw PipelineError.invalidImage }
                        nativeImage = image
                    } else {
                        nativeImage = try shared.decoded(draftSize: nil)
                    }
                    var dependencies = VisionV1Dependencies()
                    if let runner = inference as? CoreMLRunner {
                        dependencies.runYOLO = { role, image, orientation, confidence, iou, cancelled in
                            let result: InferenceResult
                            do { result = try runner.runVision(role: role, image: image, orientation: orientation, confidence: confidence, iou: iou, isCancelled: cancelled) }
                            catch let failure as InferenceExecutionFailure {
                                visionTrace.record(models: failure.executedModels, summary: failure.summary ?? InferenceSummary())
                                throw failure.cause
                            }
                            visionTrace.record(models: result.executedModels, summary: result.summary)
                            struct Payload: Encodable { let modelRole: String; let detections: [ObjectDetection] }
                            let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
                            return try encoder.encode(Payload(modelRole: role, detections: result.detections ?? []))
                        }
                        dependencies.runEmbedding = { role, image, orientation, cancelled in
                            let result: InferenceResult
                            do { result = try runner.runVision(role: role, image: image, orientation: orientation, isCancelled: cancelled) }
                            catch let failure as InferenceExecutionFailure {
                                visionTrace.record(models: failure.executedModels, summary: failure.summary ?? InferenceSummary())
                                throw failure.cause
                            }
                            visionTrace.record(models: result.executedModels, summary: result.summary)
                            guard let embedding = result.embeddings[role] else { throw VisionV1BackendError.unavailable }
                            return try JSONEncoder().encode(embedding)
                        }
                    }
                    struct Input: Encodable { let step: String; let image: ImageMetadata }
                    var results: [WasmPluginOutput] = []
                    let deadline = wasmDeadline()
                    for step in selection.wasmSteps {
                        try Task.checkCancellation()
                        let module: RegisteredWasmStep
                        do {
                            guard let found = try await registry.module(forStep: step) else { throw InferenceError(code: "unsupported_step", message: "Módulo removido: \(step).", status: 400) }
                            guard !selection.streamPipelineOnly || found.manifest.kind == .pipeline else {
                                throw InferenceError(code: "unsupported_step", message: "O stream requer um módulo pipeline.", status: 400)
                            }
                            module = found
                        } catch WasmRegistryError.ambiguousStep { throw InferenceError(code: "ambiguous_entry_step", message: "Mais de um módulo expõe \(step).", status: 409) }
                        let payload = try JSONEncoder().encode(Input(step: step, image: metadata))
                        output.wasm = WasmStepResult(engine: "WasmKit", status: "running", modules: output.wasm.modules + ["\(module.manifest.id).wasm"],
                            durationMS: output.wasm.durationMS, analysis: output.wasm.analysis)
                        let started = DispatchTime.now().uptimeNanoseconds
                        defer {
                            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                            output.wasm = WasmStepResult(engine: output.wasm.engine, status: output.wasm.status, modules: output.wasm.modules,
                                durationMS: output.wasm.durationMS + elapsed, analysis: output.wasm.analysis)
                        }
                        do {
                            let bytes = try await VisionV1HostABI(dependencies: dependencies).execute(wasm: module.wasmData, input: payload,
                                image: VisionV1Image(image: nativeImage, format: metadata.format, orientation: metadata.orientation), deadline: deadline)
                            results.append(WasmPluginOutput(step: step, module: module.manifest.id, outputBase64: bytes.base64EncodedString()))
                            output.pluginOutputs = results
                            output.wasm = WasmStepResult(engine: "WasmKit", status: "completed", modules: output.wasm.modules,
                                durationMS: output.wasm.durationMS, analysis: output.wasm.analysis)
                        } catch VisionV1Error.wasmTimeout {
                            output.wasm = WasmStepResult(engine: "WasmKit", status: "timeout", modules: output.wasm.modules, durationMS: output.wasm.durationMS, analysis: output.wasm.analysis)
                            throw InferenceError(code: "wasm_timeout", message: "Prazo ou cancelamento cooperativo do módulo Wasm.", status: 503)
                        }
                        catch VisionV1Error.wasmTrap(_) {
                            output.wasm = WasmStepResult(engine: "WasmKit", status: "trap", modules: output.wasm.modules, durationMS: output.wasm.durationMS, analysis: output.wasm.analysis)
                            throw InferenceError(code: "wasm_trap", message: "Falha no módulo Wasm.", status: 422)
                        }
                        catch VisionV1Error.conservingResources { throw InferenceError(code: "conserving_resources", message: "Memória ou temperatura indisponível.", status: 503) }
                    }
                }
                if let cascade = selection.cascadeRole, var result = output.inference {
                    let parentDetections = result.detections ?? []
                    let cropDecodeStart = DispatchTime.now().uptimeNanoseconds
                    let rgb: RGBImage = try await withCheckedThrowingContinuation { continuation in
                        queue.async {
                            continuation.resume(with: Result { try ImagePreprocessor.decode(imageData, metadata: metadata, draftSize: nil, shared: shared) })
                        }
                    }
                    result.decodeMS += Double(DispatchTime.now().uptimeNanoseconds - cropDecodeStart) / 1_000_000
                    result.cascadeDetections = []
                    for (index, parent) in parentDetections.enumerated() {
                        try Task.checkCancellation()
                        let cropStart = DispatchTime.now().uptimeNanoseconds
                        let crop: (Data, DetectionBox) = try await withCheckedThrowingContinuation { continuation in
                            queue.async { continuation.resume(with: Result { try StreamImage.crop(rgb, detection: parent) }) }
                        }
                        try Task.checkCancellation()
                        result.decodeMS += Double(DispatchTime.now().uptimeNanoseconds - cropStart) / 1_000_000
                        output.inference = result
                        var childSelection = try PipelineSelection.parse(models: cascade, steps: nil)
                        childSelection.detectionOptions = selection.detectionOptions
                        let child = try await execute(imageData: crop.0, waitMS: nil, selection: childSelection)
                        guard let childResult = child.inference else { throw PipelineError.invalidImage }
                        result.cascadeDetections?.append(CascadeDetection(parentIndex: index, detections:
                            StreamImage.remap(childResult.detections ?? [], crop: crop.1, metadata: metadata)))
                        result.decodeMS += child.metadataMS + childResult.decodeMS
                        result.loadMS += childResult.loadMS; result.inferMS += childResult.inferMS
                        result.postprocessMS += childResult.postprocessMS
                        result.cacheEvents += childResult.cacheEvents; result.executedModels += childResult.executedModels
                        output.inference = result
                    }
                    output.inference = result
                }
                if selection.includesThumbnail {
                    try Task.checkCancellation()
                    inference?.reportActivity(.thumbnail, model: nil)
                    thumbnailStart = DispatchTime.now().uptimeNanoseconds
                    output.thumbnail = try await thumbnails.render(shared, options: selection.thumbnailOptions)
                    output.thumbnailMS = Double(DispatchTime.now().uptimeNanoseconds - thumbnailStart!) / 1_000_000
                }
                output.imageDecodeCount = shared.decodeCount
                return output
            } catch let failure as PipelineExecutionFailure {
                var summary = output.inference?.summary ?? InferenceSummary()
                summary.decodeMS += failure.inferenceSummary?.decodeMS ?? 0
                summary.loadMS += failure.inferenceSummary?.loadMS ?? 0
                summary.inferMS += failure.inferenceSummary?.inferMS ?? 0
                summary.cacheEvents += failure.inferenceSummary?.cacheEvents ?? []
                throw PipelineExecutionFailure(cause: failure.cause, image: metadata, wasm: output.wasm,
                    executedModels: (output.inference?.executedModels ?? []) + failure.executedModels,
                    inferenceSummary: summary, metadataMS: milliseconds)
            } catch let failure as InferenceExecutionFailure {
                throw PipelineExecutionFailure(cause: failure.cause, image: metadata, wasm: output.wasm, executedModels: failure.executedModels,
                                               inferenceSummary: failure.summary, metadataMS: milliseconds)
            } catch {
                let duration = thumbnailStart.map { Double(DispatchTime.now().uptimeNanoseconds - $0) / 1_000_000 }
                throw PipelineExecutionFailure(cause: error, image: metadata, wasm: output.wasm,
                    executedModels: output.inference?.executedModels ?? [], inferenceSummary: output.inference?.summary,
                    metadataMS: milliseconds, thumbnailMS: duration)
            }
        } catch let failure as WasmExecutionFailure {
            throw PipelineExecutionFailure(cause: failure.cause, image: metadata, wasm: failure.result, metadataMS: milliseconds)
        }
    }
}
