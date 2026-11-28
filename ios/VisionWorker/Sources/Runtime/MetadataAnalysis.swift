import Foundation
@_spi(Fuzzing) import WasmKit

struct MetadataAnalysis: Codable, Sendable {
    let schemaVersion: Int
    let kind: String
    let displayWidth: Int
    let displayHeight: Int
    let aspectRatio: String
    let pixelCount: UInt64
    let megapixels: Double
    let flags: [String]
    let pixelsSampled: Bool

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", kind, displayWidth = "display_width"
        case displayHeight = "display_height", aspectRatio = "aspect_ratio", pixelCount = "pixel_count"
        case megapixels, flags, pixelsSampled = "pixels_sampled"
    }

    func isValid(for image: ImageMetadata) -> Bool {
        guard let width = UInt32(exactly: image.width), let height = UInt32(exactly: image.height),
              schemaVersion == 1, kind == "metadata", !pixelsSampled,
              displayWidth == (image.orientation >= 5 ? image.height : image.width),
              displayHeight == (image.orientation >= 5 ? image.width : image.height),
              pixelCount == UInt64(width) * UInt64(height),
              megapixels.isFinite, abs(megapixels - Double(pixelCount) / 1_000_000) <= 0.000001,
              !aspectRatio.isEmpty, aspectRatio.count <= 32,
              flags.count <= 8, flags.allSatisfy({ !$0.isEmpty && $0.count <= 32 }) else { return false }
        return true
    }
}

/// Runs on the pipeline executor, with an isolated instance and no host imports.
enum MetadataAnalysisRunner {
    static func execute(url: URL, image: ImageMetadata) throws -> MetadataAnalysis {
        let encoder = JSONEncoder()
        let input = try encoder.encode(image)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard input.count <= 4096, let bytes = try file.read(upToCount: 256 * 1024 + 1),
              bytes.count <= 256 * 1024 else { throw WasmStepError.invalidModule }
        let module = try parseWasm(bytes: Array(bytes))
        let store = Store(engine: Engine())
        store.resourceLimiter = MetadataAnalysisLimits()
        let instance = try module.instantiate(store: store)
        guard let memory = instance.exports[memory: "memory"],
              let alloc = instance.exports[function: "alloc"],
              alloc.type.parameters == [.i32], alloc.type.results == [.i32],
              let analyze = instance.exports[function: "analyze_metadata"],
              analyze.type.parameters == [.i32, .i32], analyze.type.results == [.i64],
              case .i32(let pointer)? = try alloc([.i32(UInt32(input.count))]).first
        else { throw WasmStepError.invalidModule }
        let start = Int(pointer)
        guard pointer > 0, start <= memory.data.count, input.count <= memory.data.count - start else {
            throw WasmStepError.invalidModule
        }
        memory.withUnsafeMutableBufferPointer(offset: UInt(start), count: input.count) { buffer in
            input.withUnsafeBytes { buffer.copyMemory(from: $0) }
        }
        try Task.checkCancellation()
        guard case .i64(let packed)? = try analyze([.i32(pointer), .i32(UInt32(input.count))]).first else {
            throw WasmStepError.invalidModule
        }
        try Task.checkCancellation()
        let outputStart = Int(UInt32(truncatingIfNeeded: packed >> 32))
        let count = Int(UInt32(truncatingIfNeeded: packed))
        let finalMemory = memory.data
        guard count > 0, count <= 4096, outputStart <= finalMemory.count,
              count <= finalMemory.count - outputStart,
              let result = try? JSONDecoder().decode(MetadataAnalysis.self,
                  from: Data(finalMemory[outputStart..<(outputStart + count)])),
              result.isValid(for: image) else { throw WasmStepError.invalidModule }
        return result
    }
}

private struct MetadataAnalysisLimits: ResourceLimiter {
    func limitMemoryGrowth(to desired: Int) throws -> Bool { desired <= 4 * 1_048_576 }
    func limitTableGrowth(to desired: Int) throws -> Bool { desired <= 1024 }
}
