import Foundation
@_spi(Fuzzing) import WasmKit

struct WasmStepResult: Codable, Sendable {
    let engine: String
    let status: String
}

protocol WasmRuntime: Sendable {
    func processMetadata(_ metadata: ImageMetadata) async throws -> WasmStepResult
}

enum WasmStepError: Error {
    case invalidModule, rejected
}

private struct MetadataLimits: ResourceLimiter {
    func limitMemoryGrowth(to desired: Int) throws -> Bool { desired <= 4 * 1_048_576 }
    func limitTableGrowth(to desired: Int) throws -> Bool { desired <= 1024 }
}

struct MetadataWasmRuntime: WasmRuntime {
    let localModule: URL
    let bundledModule: URL?

    init(localModule: URL = URL.documentsDirectory.appending(path: "validate.wasm"),
         bundledModule: URL? = Bundle.main.url(forResource: "validate", withExtension: "wasm")) {
        self.localModule = localModule
        self.bundledModule = bundledModule
    }

    func processMetadata(_ metadata: ImageMetadata) async throws -> WasmStepResult {
        let url = FileManager.default.fileExists(atPath: localModule.path) ? localModule : bundledModule
        guard let url else { return WasmStepResult(engine: "native", status: "fallback") }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 256 * 1024
        guard let bytes = try file.read(upToCount: limit + 1), bytes.count <= limit else {
            throw WasmStepError.invalidModule
        }
        let module = try parseWasm(bytes: Array(bytes))
        let store = Store(engine: Engine())
        store.resourceLimiter = MetadataLimits()
        let instance = try module.instantiate(store: store)
        guard let validate = instance.exports[function: "validate"],
              validate.type.parameters == [.i32, .i32], validate.type.results == [.i32],
              let width = UInt32(exactly: metadata.width), let height = UInt32(exactly: metadata.height)
        else { throw WasmStepError.invalidModule }
        guard try validate([.i32(width), .i32(height)]) == [.i32(1)] else { throw WasmStepError.rejected }
        return WasmStepResult(engine: "WasmKit", status: "validated")
    }
}
