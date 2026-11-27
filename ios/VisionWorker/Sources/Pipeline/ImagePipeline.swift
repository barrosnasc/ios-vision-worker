import Foundation
import ImageIO

struct ImageMetadata: Codable, Sendable {
    let width: Int
    let height: Int
    let format: String
    let frameCount: Int
}

struct PipelineOutput: Sendable {
    let image: ImageMetadata
    let metadataMS: Double
    let wasm: WasmStepResult
}

protocol ImagePipeline: Sendable {
    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput
}

extension ImagePipeline {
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

    init(wasm: any WasmRuntime = MetadataWasmRuntime()) { self.wasm = wasm }

    func execute(imageData: Data, waitMS: UInt32?) async throws -> PipelineOutput {
        try Task.checkCancellation()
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
                        frameCount: CGImageSourceGetCount(source)
                    )
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    return .success((metadata, elapsed))
                }
                continuation.resume(with: result)
            }
        }
        try Task.checkCancellation()
        return PipelineOutput(
            image: metadata, metadataMS: milliseconds,
            wasm: try await wasm.processMetadata(metadata, waitMS: waitMS)
        )
    }
}
