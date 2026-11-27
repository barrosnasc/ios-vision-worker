import Foundation

struct WasmStepResult: Codable, Sendable {
    let engine: String
    let status: String
}

protocol WasmRuntime: Sendable {
    func processMetadata(_ metadata: ImageMetadata) async throws -> WasmStepResult
}

struct StubWasmRuntime: WasmRuntime {
    func processMetadata(_ metadata: ImageMetadata) async throws -> WasmStepResult {
        WasmStepResult(engine: "stub", status: "not_implemented")
    }
}
