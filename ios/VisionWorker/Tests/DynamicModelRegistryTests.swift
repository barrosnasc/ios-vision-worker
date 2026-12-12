import XCTest
@testable import VisionWorker

@MainActor
final class DynamicModelRegistryTests: XCTestCase {
    private func registry(_ root: URL, failCompilation: Bool = false) -> DynamicModelRegistry {
        DynamicModelRegistry(baseURL: root, extract: { archive, destination in
            let package = destination.appending(path: "model.mlpackage")
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            try Data(contentsOf: archive).write(to: package.appending(path: "weights"))
            return package
        }, compile: { package in
            if failCompilation { throw CocoaError(.fileReadCorruptFile) }
            let compiled = package.deletingLastPathComponent().appending(path: "model.mlmodelc")
            try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: package.appending(path: "weights"), to: compiled.appending(path: "weights"))
            return compiled
        }, validateContract: { _, _ in })
    }
    private func meta(_ data: Data, role: String = "vehicle_full", hash: String? = nil) -> DynamicModelMetadata {
        DynamicModelMetadata(role: role, kind: "yolo", weightClass: "light", sha256: hash ?? DynamicModelRegistry.hash(data))
    }
    private func root() -> URL { URL.temporaryDirectory.appending(path: UUID().uuidString) }

    func testInstallRollbackAndRemove() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = registry(root), a = Data("one".utf8), b = Data("two".utf8)
        _ = try await registry.install(role: "vehicle_full", metadata: meta(a), zipData: a)
        _ = try await registry.install(role: "vehicle_full", metadata: meta(b), zipData: b)
        let entries = await registry.list()
        XCTAssertEqual(entries.first?.sha256, DynamicModelRegistry.hash(b))
        XCTAssertEqual(entries.first?.hasRollback, true)
        let current = try XCTUnwrap(registry.resolve(role: "vehicle_full"))
        XCTAssertEqual(try Data(contentsOf: current.compiledURL.appending(path: "weights")), b)
        _ = try await registry.rollback(role: "vehicle_full")
        let restored = try XCTUnwrap(registry.resolve(role: "vehicle_full"))
        XCTAssertEqual(try Data(contentsOf: restored.compiledURL.appending(path: "weights")), a)
        try await registry.remove(role: "vehicle_full")
        XCTAssertNil(registry.resolve(role: "vehicle_full"))
    }

    func testInvalidHashAndPathTraversal() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = registry(root), data = Data("model".utf8)
        do { _ = try await registry.install(role: "vehicle_full", metadata: meta(data, hash: "bad"), zipData: data); XCTFail("hash") }
        catch DynamicModelRegistryError.hashMismatch {} catch { XCTFail("\(error)") }
        do { _ = try await registry.install(role: "../escape", metadata: meta(data, role: "../escape"), zipData: data); XCTFail("role") }
        catch DynamicModelRegistryError.invalidRole {} catch { XCTFail("\(error)") }
        let zip = try XCTUnwrap(Data(base64Encoded: "UEsDBBQAAAAAACiChl2DFtyMAQAAAAEAAAAYAAAALi4vZXNjYXBlLm1scGFja2FnZS9maWxleFBLAQIUAxQAAAAAACiChl2DFtyMAQAAAAEAAAAYAAAAAAAAAAAAAACAAQAAAAAuLi9lc2NhcGUubWxwYWNrYWdlL2ZpbGVQSwUGAAAAAAEAAQBGAAAANwAAAAAA"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archive = root.appending(path: "bad.zip"); try zip.write(to: archive)
        XCTAssertThrowsError(try DynamicModelRegistry.extractArchive(archive, root.appending(path: "out")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.deletingLastPathComponent().appending(path: "escape.mlpackage").path))
        XCTAssertThrowsError(try DynamicModelRegistry.validateContract(meta(data), root))
        let invalidKind = DynamicModelMetadata(role: "vehicle_full", kind: "onnx", weightClass: "light", sha256: DynamicModelRegistry.hash(data))
        do { _ = try await registry.install(role: "vehicle_full", metadata: invalidKind, zipData: data); XCTFail("kind") }
        catch DynamicModelRegistryError.invalidMetadata {} catch { XCTFail("\(error)") }
    }

    func testCompilationFailureDoesNotPromote() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let data = Data("one".utf8)
        let registry = registry(root, failCompilation: true)
        do { _ = try await registry.install(role: "vehicle_full", metadata: meta(data), zipData: data); XCTFail("compile") } catch {}
        XCTAssertNil(registry.resolve(role: "vehicle_full"))
    }

    func testCompilationFailureCleansStaging() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let probe = StagingProbe(), data = Data("test".utf8)
        let registry = DynamicModelRegistry(baseURL: root, extract: { archive, destination in
            let package = destination.appending(path: "model.mlpackage")
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            probe.set(destination.deletingLastPathComponent())
            return package
        }, compile: { _ in throw CocoaError(.fileReadCorruptFile) }, validateContract: { _, _ in })
        do { _ = try await registry.install(role: "vehicle_full", metadata: meta(data), zipData: data); XCTFail("compile") } catch {}
        let temporary = try XCTUnwrap(probe.get())
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
    }

    func testMaintenanceInvalidatesCacheOnSwapAndRollback() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = registry(root), cache = ModelCacheProbe()
        let worker = WorkerService(pipeline: ImageIOPipeline(), cache: cache, modelRegistry: registry,
            sampleResources: { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) })
        let a = Data("one".utf8), b = Data("two".utf8)
        _ = try await worker.installModel(role: "vehicle_full", metadata: meta(a), data: a)
        _ = try await worker.installModel(role: "vehicle_full", metadata: meta(b), data: b)
        _ = try await worker.rollbackModel(role: "vehicle_full")
        let releases = await cache.releases
        XCTAssertEqual(releases, 3)
    }

    func testDynamicModelTakesPriorityAndRemovalRestoresFixture() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let fixtures = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Fixtures", withExtension: nil))
        let yolo = fixtures.appending(path: "vehicle_full")
        let registry = DynamicModelRegistry(baseURL: root, extract: { _, destination in
            for file in ["metadata.json", "labels.json"] {
                try FileManager.default.copyItem(at: yolo.appending(path: file), to: destination.appending(path: file))
            }
            let package = destination.appending(path: "model.mlpackage")
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            return package
        }, compile: { package in
            let model = package.deletingLastPathComponent().appending(path: "bad.mlmodelc")
            try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
            return model
        })
        let resources: @Sendable () -> ResourceSample = { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) }
        let runner = CoreMLRunner(directory: fixtures, registry: registry, resources: resources)
        let worker = WorkerService(pipeline: ImageIOPipeline(inference: runner), cache: runner, modelRegistry: registry, sampleResources: resources)
        await worker.setAccepting(true)
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC"))
        let selection = try PipelineSelection.parse(models: "vehicle_full", steps: nil)
        _ = try await worker.run(imageData: png, selection: selection)
        let bytes = Data("replacement".utf8)
        _ = try await worker.installModel(role: "vehicle_full", metadata: meta(bytes), data: bytes)
        let active = await runner.activeModel
        XCTAssertNil(active)
        do { _ = try await worker.run(imageData: png, selection: selection); XCTFail("dynamic model must override the fixture") }
        catch let error as InferenceError { XCTAssertEqual(error.code, "coreml_failed") }
        try await worker.removeModel(role: "vehicle_full")
        _ = try await worker.run(imageData: png, selection: selection)
    }

    func testHTTPAndConservation() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let reg = registry(root), data = Data("one".utf8)
        let worker = WorkerService(modelRegistry: reg, sampleResources: { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) })
        let encoded = try JSONEncoder().encode(meta(data))
        func req(_ method: String, _ path: String, upload: Bool = false) -> HTTPRequest {
            HTTPRequest(method: method, path: path, headers: upload ? ["content-length": String(data.count), "x-model-metadata": String(decoding: encoded, as: UTF8.self)] : [:], body: upload ? data : Data())
        }
        var response = await PipelineRouter.route(req("PUT", "/models/vehicle_full", upload: true), worker: worker)
        XCTAssertEqual(response.status, 200)
        response = await PipelineRouter.route(req("GET", "/models"), worker: worker)
        XCTAssertEqual(response.status, 200)
        response = await PipelineRouter.route(req("POST", "/models/vehicle_full/rollback"), worker: worker)
        XCTAssertEqual(response.status, 404)
        response = await PipelineRouter.route(req("PUT", "/models/vehicle_full", upload: true), worker: worker)
        XCTAssertEqual(response.status, 200)
        response = await PipelineRouter.route(req("POST", "/models/vehicle_full/rollback"), worker: worker)
        XCTAssertEqual(response.status, 200)
        response = await PipelineRouter.route(req("DELETE", "/models/vehicle_full"), worker: worker)
        XCTAssertEqual(response.status, 200)
        response = await PipelineRouter.route(req("DELETE", "/models/vehicle_full"), worker: worker)
        XCTAssertEqual(response.status, 404)
        let hot = WorkerService(modelRegistry: reg, sampleResources: { ResourceSample(thermal: .critical, availableMemoryBytes: 2_000_000_000) })
        response = await PipelineRouter.route(req("PUT", "/models/vehicle_full", upload: true), worker: hot)
        XCTAssertEqual(response.status, 503)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual((body["error"] as? [String: Any])?["code"] as? String, "conserving_resources")
    }

    func testNewYOLOStepIsAdvertisedAndSelectable() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = registry(root), bytes = Data("model".utf8)
        let worker = WorkerService(modelRegistry: registry, sampleResources: { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) })
        _ = try await worker.installModel(role: "custom_yolo", metadata: meta(bytes, role: "custom_yolo"), data: bytes)
        let health = await worker.snapshot()
        XCTAssertTrue(health.supportedSteps.contains("custom_yolo"))
        let selection = try PipelineSelection.parse(models: "custom_yolo", steps: nil, dynamicModels: ["custom_yolo": "yolo"])
        XCTAssertEqual(selection.models, ["custom_yolo"])
        XCTAssertTrue(selection.wasmSteps.isEmpty)
    }
}

private final class StagingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var path: URL?
    func set(_ value: URL) { lock.withLock { path = value } }
    func get() -> URL? { lock.withLock { path } }
}

private actor ModelCacheProbe: ModelCache {
    var activeModel: String? { "vehicle_full" }
    private(set) var releases = 0
    func releaseActiveModel() async { releases += 1 }
}
