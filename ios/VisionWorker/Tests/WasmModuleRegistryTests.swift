import XCTest
@testable import VisionWorker

@MainActor
final class WasmModuleRegistryTests: XCTestCase {
    private let emptyWasm = Data([0, 97, 115, 109, 1, 0, 0, 0])
    private let otherWasm = Data([0, 97, 115, 109, 1, 0, 0, 0, 0, 2, 1, 97])

    private func manifest(_ data: Data, id: String = "exif", kind: WasmModuleKind = .analyzer,
                          abi: Int = 1, version: String = "1", hash: String? = nil,
                          step: String? = "exif", requires: [String] = []) -> WasmModuleManifest {
        WasmModuleManifest(id: id, kind: kind, abiVersion: abi, version: version,
                           sha256: hash ?? WasmModuleRegistry.hash(data), entryStep: step, requires: requires)
    }

    private func directory() throws -> URL {
        let result = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: true)
        return result
    }

    func testInstallListOverwriteRollbackRemoveAndBundledFallback() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appending(path: "ui.wasm")
        try emptyWasm.write(to: bundle)
        let registry = WasmModuleRegistry(baseURL: root.appending(path: "modules"), bundled: ["ui": bundle])
        var items = await registry.list()
        XCTAssertEqual(items.first?.source, "bundled")
        let first = manifest(emptyWasm, id: "ui", kind: .ui, step: nil)
        let second = manifest(otherWasm, id: "ui", kind: .ui, version: "2", step: nil)
        _ = try await registry.install(id: "ui", manifest: first, wasmData: emptyWasm)
        _ = try await registry.install(id: "ui", manifest: second, wasmData: otherWasm)
        items = await registry.list()
        XCTAssertEqual(items.first?.version, "2")
        XCTAssertEqual(items.first?.source, "dynamic")
        XCTAssertEqual(items.first?.hasRollback, true)
        let path = root.appending(path: "modules/ui")
        XCTAssertEqual(try Data(contentsOf: path.appending(path: "current.wasm")), otherWasm)
        XCTAssertEqual(try Data(contentsOf: path.appending(path: "previous.wasm")), emptyWasm)
        let previousManifest = try JSONDecoder().decode(WasmModuleManifest.self,
            from: Data(contentsOf: path.appending(path: "previous.manifest.json")))
        XCTAssertEqual(previousManifest, first)
        let reopened = WasmModuleRegistry(baseURL: root.appending(path: "modules"), bundled: ["ui": bundle])
        let reopenedItems = await reopened.list()
        XCTAssertEqual(reopenedItems.first?.version, "2")
        let restored = try await registry.rollback(id: "ui")
        XCTAssertEqual(restored.version, "1")
        let bytes = await registry.dynamicData(id: "ui")
        XCTAssertEqual(bytes, emptyWasm)
        try await registry.remove(id: "ui")
        items = await registry.list()
        XCTAssertEqual(items.first?.source, "bundled")
        do { try await registry.remove(id: "ui"); XCTFail("expected notFound") }
        catch WasmRegistryError.notFound {} catch { XCTFail("unexpected \(error)") }
    }

    func testInvalidUploadsLeaveCurrentUntouched() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = WasmModuleRegistry(baseURL: root, bundled: [:])
        _ = try await registry.install(id: "exif", manifest: manifest(emptyWasm), wasmData: emptyWasm)
        let invalid: [(String, WasmModuleManifest, Data)] = [
            ("exif", manifest(otherWasm, hash: String(repeating: "0", count: 64)), otherWasm),
            ("exif", manifest(otherWasm, abi: 2), otherWasm),
            ("exif", manifest(otherWasm, requires: ["unsupported"]), otherWasm),
            ("../escape", manifest(otherWasm, id: "../escape"), otherWasm),
            ("exif", manifest(Data([1, 2])), Data([1, 2]))
        ]
        for (id, candidate, bytes) in invalid {
            do { _ = try await registry.install(id: id, manifest: candidate, wasmData: bytes); XCTFail("expected rejection") }
            catch {}
            let current = await registry.dynamicData(id: "exif")
            XCTAssertEqual(current, emptyWasm)
            let items = await registry.list()
            XCTAssertEqual(items.first?.hasRollback, false)
        }
        do { _ = try await registry.rollback(id: "exif"); XCTFail("expected notFound") }
        catch WasmRegistryError.notFound {} catch { XCTFail("unexpected \(error)") }
    }

    func testConcurrentListingsObserveWholeGenerations() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = WasmModuleRegistry(baseURL: root, bundled: [:])
        let one = manifest(emptyWasm, version: "1")
        let two = manifest(otherWasm, version: "2")
        _ = try await registry.install(id: "exif", manifest: one, wasmData: emptyWasm)
        let first = emptyWasm, second = otherWasm
        let writer = Task {
            for index in 0..<20 {
                _ = try await registry.install(id: "exif", manifest: index.isMultiple(of: 2) ? two : one,
                                               wasmData: index.isMultiple(of: 2) ? second : first)
            }
        }
        for _ in 0..<50 {
            let items = await registry.list()
            let item = try XCTUnwrap(items.first)
            XCTAssertEqual(item.sha256, item.version == "1" ? one.sha256 : two.sha256)
        }
        try await writer.value
    }

    func testVisionImportsAreValidatedWithoutRunningStart() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = WasmModuleRegistry(baseURL: root, bundled: [:])
        let allowed = try XCTUnwrap(Data(base64Encoded: "AGFzbQEAAAABBwFgAn9/AX8CHQEJdmlzaW9uX3YxD2hvc3RfcmVhZF9pbnB1dAAA"))
        _ = try await registry.install(id: "exif", manifest: manifest(allowed), wasmData: allowed)
        let rejected = [
            "AGFzbQEAAAABBwFgAn9/AX8CGAEEZXZpbA9ob3N0X3JlYWRfaW5wdXQAAA==",
            "AGFzbQEAAAABBAFgAAACGgEJdmlzaW9uX3YxDGhvc3RfdW5rbm93bgAA",
            "AGFzbQEAAAACHgEJdmlzaW9uX3YxD2hvc3RfcmVhZF9pbnB1dAIAAQ=="
        ]
        for encoded in rejected {
            let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
            do {
                _ = try await registry.install(id: "exif", manifest: manifest(bytes), wasmData: bytes)
                XCTFail("expected unsupported import")
            } catch WasmRegistryError.unsupportedImport {} catch { XCTFail("unexpected \(error)") }
            let current = await registry.dynamicData(id: "exif")
            XCTAssertEqual(current, allowed)
        }
    }

    func testStepLookupReturnsSnapshotAndRejectsAmbiguity() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = WasmModuleRegistry(baseURL: root, bundled: [:])
        _ = try await registry.install(id: "exif", manifest: manifest(emptyWasm, step: "blur"), wasmData: emptyWasm)
        let saved = try await registry.module(forStep: "blur")
        XCTAssertEqual(saved?.wasmData, emptyWasm)
        _ = try await registry.install(id: "exif", manifest: manifest(otherWasm, version: "2", step: "blur"), wasmData: otherWasm)
        XCTAssertEqual(saved?.wasmData, emptyWasm)
        let current = try await registry.module(forStep: "blur")
        XCTAssertEqual(current?.wasmData, otherWasm)
        _ = try await registry.install(id: "second", manifest: manifest(emptyWasm, id: "second", kind: .pipeline, step: "blur"), wasmData: emptyWasm)
        do { _ = try await registry.module(forStep: "blur"); XCTFail("expected ambiguity") }
        catch WasmRegistryError.ambiguousStep {} catch { XCTFail("unexpected \(error)") }
    }

    func testImportSectionBoundsAreChecked() {
        let invalid: [Data] = [
            Data([0, 97, 115, 109, 1, 0, 0, 0, 2, 8, 1]),
            Data([0, 97, 115, 109, 1, 0, 0, 0, 2, 0xff, 0xff, 0xff, 0xff, 0x1f]),
            Data([0, 97, 115, 109, 1, 0, 0, 0, 2, 1, 1])
        ]
        for bytes in invalid { XCTAssertThrowsError(try VisionV1Imports.validate(bytes)) }
    }

    func testHTTPRoutesAndHealthDiscovery() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = WasmModuleRegistry(baseURL: root, bundled: [:])
        let worker = WorkerService(moduleRegistry: registry)
        func request(_ method: String, _ path: String, _ data: Data = Data(), _ headers: [String: String] = [:]) -> HTTPRequest {
            HTTPRequest(method: method, path: path, headers: headers, body: data)
        }
        func upload(_ data: Data, _ version: String) throws -> HTTPRequest {
            let encoded = try JSONEncoder().encode(manifest(data, version: version, step: "blur", requires: ["image_info"]))
            return request("PUT", "/modules/exif", data, ["content-length": String(data.count), "x-module-manifest": String(decoding: encoded, as: UTF8.self)])
        }
        var response = await PipelineRouter.route(request("GET", "/modules"), worker: worker)
        XCTAssertEqual(response.status, 200)
        response = await PipelineRouter.route(request("POST", "/modules/exif/rollback"), worker: worker)
        XCTAssertEqual(response.status, 404)
        response = await PipelineRouter.route(request("PUT", "/modules/exif", emptyWasm), worker: worker)
        XCTAssertEqual(response.status, 400)
        let errorBody = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual(errorBody["code"] as? String, "invalid_module_upload")
        let mismatched = try JSONEncoder().encode(manifest(emptyWasm, id: "another"))
        response = await PipelineRouter.route(request("PUT", "/modules/exif", emptyWasm,
            ["content-length": String(emptyWasm.count), "x-module-manifest": String(decoding: mismatched, as: UTF8.self)]), worker: worker)
        XCTAssertEqual(response.status, 400)
        let unknownImport = try XCTUnwrap(Data(base64Encoded: "AGFzbQEAAAABBwFgAn9/AX8CGAEEZXZpbA9ob3N0X3JlYWRfaW5wdXQAAA=="))
        response = await PipelineRouter.route(try upload(unknownImport, "bad"), worker: worker)
        XCTAssertEqual(response.status, 400)
        let rejected = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual(rejected["code"] as? String, "unsupported_import")
        response = await PipelineRouter.route(try upload(emptyWasm, "1"), worker: worker)
        XCTAssertEqual(response.status, 200)
        response = await PipelineRouter.route(request("GET", "/health"), worker: worker)
        let health = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual((health["supported_steps"] as? [String])?.filter { $0 == "blur" }.count, 1)
        response = await PipelineRouter.route(try upload(otherWasm, "2"), worker: worker)
        XCTAssertEqual(response.status, 200)
        response = await PipelineRouter.route(request("POST", "/modules/exif/rollback"), worker: worker)
        XCTAssertEqual(response.status, 200)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual(body["version"] as? String, "1")
        response = await PipelineRouter.route(request("DELETE", "/modules/exif"), worker: worker)
        XCTAssertEqual(response.status, 200)
        response = await PipelineRouter.route(request("DELETE", "/modules/exif"), worker: worker)
        XCTAssertEqual(response.status, 404)
        response = await PipelineRouter.route(request("GET", "/health"), worker: worker)
        let after = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertFalse((after["supported_steps"] as? [String] ?? []).contains("blur"))
    }

    func testDynamicUIFailureFallsBackToNative() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = WasmModuleRegistry(baseURL: root, bundled: [:])
        let trap = try XCTUnwrap(Data(base64Encoded: "AGFzbQEAAAABDAJgAX8Bf2ACf38BfgMDAgABBQMBAAEHHgMGbWVtb3J5AgAFYWxsb2MAAAlyZW5kZXJfdWkAAQoKAgQAQQALAwAACw=="))
        _ = try await registry.install(id: "ui", manifest: manifest(trap, id: "ui", kind: .ui, step: nil), wasmData: trap)
        let renderer = OLEDUIRenderer(moduleURL: root.appending(path: "missing"), bundledModule: nil, registry: registry)
        let snapshot = WorkerSnapshot(status: "ok", state: .idle, thermalState: .nominal, availableMemoryMB: 1024,
            queueDepth: 0, activeModel: nil, completedJobs: 0, failedJobs: 0, estimatedMS: nil, confidence: nil,
            jobs: [], recentAccesses: [])
        let input = OLEDUIInput(snapshot: snapshot, ipv4: "192.0.2.1", port: 8085, listenerState: "ready")
        let rendered = await renderer.renderDetailed(input)
        XCTAssertEqual(rendered.diagnostics.source, "modules/ui")
        XCTAssertNil(rendered.layout)

        let bundledUI = try XCTUnwrap(Bundle.main.url(forResource: "ui", withExtension: "wasm"))
        let validUI = try Data(contentsOf: bundledUI)
        _ = try await registry.install(id: "ui", manifest: manifest(validUI, id: "ui", kind: .ui, step: nil), wasmData: validUI)
        let validResult = await renderer.renderDetailed(input)
        XCTAssertEqual(validResult.diagnostics.source, "modules/ui")
        XCTAssertNotNil(validResult.layout)
    }
}
