import Foundation
import ImageIO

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
}

struct PipelineOutput: Sendable {
    let image: ImageMetadata
    let metadataMS: Double
    let wasm: WasmStepResult
    var inference: InferenceResult? = nil
}

protocol ImagePipeline: Sendable {
    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput
    func execute(imageData: Data, waitMS: UInt32?, selection: PipelineSelection) async throws -> PipelineOutput
}

extension ImagePipeline {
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

    init(wasm: any WasmRuntime = MetadataWasmRuntime(), inference: (any ImageInference)? = nil) {
        self.wasm = wasm; self.inference = inference
    }

    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        try await execute(imageData: imageData, waitMS: waitMS, selection: .metadata)
    }

    func execute(imageData: Data, waitMS: UInt32?, selection: PipelineSelection) async throws -> PipelineOutput {
        try Task.checkCancellation()
        inference?.reportActivity(.metadata, model: nil)
        let (metadata, milliseconds): (ImageMetadata, Double) = try await withCheckedThrowingContinuation {
            continuation in
            queue.async {
                let result: Result<(ImageMetadata, Double), Error> = autoreleasepool {
                    let start = DispatchTime.now().uptimeNanoseconds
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
            do {
                var output = PipelineOutput(image: metadata, metadataMS: milliseconds, wasm: wasmResult)
                if !selection.isEmpty {
                    guard let inference else { throw InferenceError(code: "inference_unavailable", message: "Runner Core ML ausente.", status: 503) }
                    output.inference = try await inference.run(imageData: imageData, metadata: metadata, selection: selection)
                }
                return output
            } catch let failure as InferenceExecutionFailure {
                throw PipelineExecutionFailure(cause: failure.cause, image: metadata, wasm: wasmResult, executedModels: failure.executedModels,
                                               inferenceSummary: failure.summary, metadataMS: milliseconds)
            } catch { throw PipelineExecutionFailure(cause: error, image: metadata, wasm: wasmResult, metadataMS: milliseconds) }
        } catch let failure as WasmExecutionFailure {
            throw PipelineExecutionFailure(cause: failure.cause, image: metadata, wasm: failure.result, metadataMS: milliseconds)
        }
    }
}
