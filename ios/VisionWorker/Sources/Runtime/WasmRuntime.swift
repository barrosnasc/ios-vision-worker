import Foundation
@_spi(Fuzzing) import WasmKit

struct WasmStepResult: Codable, Sendable {
    let engine: String
    let status: String
    let modules: [String]
    let durationMS: Double
    let analysis: MetadataAnalysis?

    init(engine: String, status: String, modules: [String] = [], durationMS: Double = 0,
         analysis: MetadataAnalysis? = nil) {
        self.engine = engine
        self.status = status
        self.modules = modules
        self.durationMS = durationMS
        self.analysis = analysis
    }
}

struct WasmExecutionFailure: Error {
    let cause: any Error
    let result: WasmStepResult
}

protocol WasmRuntime: Sendable {
    func processMetadata(_ metadata: ImageMetadata, waitMS: UInt32?) async throws -> WasmStepResult
}

extension WasmRuntime {
    func processMetadata(_ metadata: ImageMetadata) async throws -> WasmStepResult {
        try await processMetadata(metadata, waitMS: nil)
    }
}

enum WasmStepError: Error {
    case invalidModule, rejected, waitLimitExceeded
}

private struct MetadataLimits: ResourceLimiter {
    func limitMemoryGrowth(to desired: Int) throws -> Bool { desired <= 4 * 1_048_576 }
    func limitTableGrowth(to desired: Int) throws -> Bool { desired <= 1024 }
}

struct MetadataWasmRuntime: WasmRuntime {
    let localModule: URL
    let bundledModule: URL?
    let localWaitModule: URL
    let bundledWaitModule: URL?
    let localAnalysisModule: URL
    let bundledAnalysisModule: URL?
    static let maximumWaitMS: UInt32 = 10_000

    init(localModule: URL = URL.documentsDirectory.appending(path: "validate.wasm"),
         bundledModule: URL? = Bundle.main.url(forResource: "validate", withExtension: "wasm"),
         localWaitModule: URL = URL.documentsDirectory.appending(path: "wait.wasm"),
         bundledWaitModule: URL? = Bundle.main.url(forResource: "wait", withExtension: "wasm"),
         localAnalysisModule: URL = URL.documentsDirectory.appending(path: "analyze.wasm"),
         bundledAnalysisModule: URL? = Bundle.main.url(forResource: "analyze", withExtension: "wasm")) {
        self.localModule = localModule
        self.bundledModule = bundledModule
        self.localWaitModule = localWaitModule
        self.bundledWaitModule = bundledWaitModule
        self.localAnalysisModule = localAnalysisModule
        self.bundledAnalysisModule = bundledAnalysisModule
    }

    func processMetadata(_ metadata: ImageMetadata, waitMS: UInt32?) async throws -> WasmStepResult {
        let start = DispatchTime.now().uptimeNanoseconds
        var modules: [String] = []
        var analysis: MetadataAnalysis?
        var status = "fallback"
        do {
            try Task.checkCancellation()
            if let waitMS {
                modules.append("wait.wasm")
                try executeWait(testDurationMS: waitMS)
                status = "waited"
            }
            try Task.checkCancellation()
            if let url = moduleURL(local: localAnalysisModule, bundled: bundledAnalysisModule) {
                modules.append("analyze.wasm")
                analysis = try MetadataAnalysisRunner.execute(url: url, image: metadata)
                status = "analyzed"
            }
            try Task.checkCancellation()
            if let url = moduleURL(local: localModule, bundled: bundledModule) {
                modules.append("validate.wasm")
                let module = try readModule(url)
                let store = Store(engine: Engine())
                store.resourceLimiter = MetadataLimits()
                let instance = try module.instantiate(store: store)
                guard let validate = instance.exports[function: "validate"],
                      validate.type.parameters == [.i32, .i32], validate.type.results == [.i32],
                      let width = UInt32(exactly: metadata.width), let height = UInt32(exactly: metadata.height)
                else { throw WasmStepError.invalidModule }
                guard try validate([.i32(width), .i32(height)]) == [.i32(1)] else { throw WasmStepError.rejected }
                status = "validated"
            }
            if modules.isEmpty { modules.append("fallback") }
            return WasmStepResult(engine: status == "fallback" ? "native" : "WasmKit", status: status,
                                  modules: modules, durationMS: Self.elapsedMS(since: start), analysis: analysis)
        } catch {
            let status: String
            switch error {
            case WasmStepError.rejected: status = "rejected"
            case WasmStepError.waitLimitExceeded: status = "wait_limit_exceeded"
            case is CancellationError: status = "cancelled"
            default: status = "invalid_module"
            }
            throw WasmExecutionFailure(cause: error, result: WasmStepResult(
                engine: "WasmKit", status: status, modules: modules,
                durationMS: Self.elapsedMS(since: start), analysis: analysis))
        }
    }

    private func executeWait(testDurationMS: UInt32) throws {
        guard (1...Self.maximumWaitMS).contains(testDurationMS),
              let url = moduleURL(local: localWaitModule, bundled: bundledWaitModule)
        else { throw WasmStepError.invalidModule }

        let module = try readModule(url)
        let store = Store(engine: Engine())
        store.resourceLimiter = MetadataLimits()
        var remainingMS = testDurationMS
        var imports = Imports()
        imports.define(module: "env", name: "wait_ms", Function(
            store: store, parameters: [.i32], results: [.i32]
        ) { _, args in
            guard case .i32(let ms) = args[0], ms <= remainingMS else {
                throw WasmStepError.waitLimitExceeded
            }
            remainingMS -= ms
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(ms) * 1_000_000
            while true {
                try Task.checkCancellation()
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadline { return [.i32(0)] }
                Thread.sleep(forTimeInterval: Double(min(deadline - now, 10_000_000)) / 1_000_000_000)
            }
        })
        let instance = try module.instantiate(store: store, imports: imports)
        guard let wait = instance.exports[function: "wait"],
              wait.type.parameters == [.i32], wait.type.results.isEmpty
        else { throw WasmStepError.invalidModule }
        _ = try wait([.i32(testDurationMS)])
    }

    private func moduleURL(local: URL, bundled: URL?) -> URL? {
        FileManager.default.fileExists(atPath: local.path) ? local : bundled
    }

    private static func elapsedMS(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    private func readModule(_ url: URL) throws -> Module {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 256 * 1024
        guard let bytes = try file.read(upToCount: limit + 1), bytes.count <= limit else {
            throw WasmStepError.invalidModule
        }
        return try parseWasm(bytes: Array(bytes))
    }
}
