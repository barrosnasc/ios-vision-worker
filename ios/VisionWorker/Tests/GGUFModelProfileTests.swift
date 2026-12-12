import XCTest
@testable import VisionWorker

final class GGUFModelProfileTests: XCTestCase {
    private func profile(role: String = "custom_encoder", dimension: Int = 1536, compute: String = "cpu_only") throws -> GGUFModelProfile {
        let data = try JSONSerialization.data(withJSONObject: [
            "schema": 1, "backend": "llama.cpp", "kind": "gguf_embedding", "role": role,
            "model_id": "example/encoder", "revision": "fixed-revision", "runtime_revision": GGUFModelProfile.backendRevision,
            "dimension": dimension, "files": [
                ["name": "encoder.gguf", "purpose": "language", "bytes": 1, "sha256": String(repeating: "0", count: 64)],
                ["name": "vision.gguf", "purpose": "vision", "bytes": 1, "sha256": String(repeating: "0", count: 64)]
            ], "prompt": "<user>{media}</user>", "add_special": true, "parse_special": true,
            "pooling": "last", "compute": compute, "context_tokens": 16384, "batch_tokens": 512,
            "threads": 4, "load_allowance_bytes": 2_300_000_000,
            "preprocessing": ["recipe": "rgb_bicubic_patch_v1", "patch_multiple": 32,
                "minimum_tokens": 64, "maximum_tokens": 8192, "exif_transpose": false]
        ])
        return try JSONDecoder().decode(GGUFModelProfile.self, from: data)
    }
    func testNewRolesAndDimensionsNeedOnlyProfiles() throws {
        for (role, dimension) in [("custom_encoder", 1536), ("another_encoder", 512)] {
            let p = try profile(role: role, dimension: dimension)
            try p.validate(role: role)
            let selection = try PipelineSelection.parse(models: role, steps: nil, dynamicModels: [role: p.selectionKind])
            XCTAssertEqual(selection.models, [role])
            XCTAssertEqual(selection.steps, [role])
            XCTAssertTrue(selection.usesGGUF)
            XCTAssertEqual(selection.modelSelection.backendProfiles, [role: p.selectionKind])
            let result = try p.normalize([Float](repeating: 2, count: dimension))
            XCTAssertEqual(result.count, dimension)
            XCTAssertEqual(result.reduce(Float(0)) { $0 + $1 * $1 }, 1, accuracy: 0.0001)
        }
    }
    func testProfilesIsolateEstimatesWhenBackendChanges() throws {
        let cpu = try profile(), metal = try profile(compute: "metal")
        XCTAssertNotEqual(cpu.digest, metal.digest)
        let a = try PipelineSelection.parse(models: cpu.role, steps: nil, dynamicModels: [cpu.role: cpu.selectionKind])
        let b = try PipelineSelection.parse(models: metal.role, steps: nil, dynamicModels: [metal.role: metal.selectionKind])
        XCTAssertNotEqual(a.profile, b.profile)
    }
    func testInvalidRolesAndOutputDimensionFailExplicitly() throws {
        for role in ["../encoder", "dino", "yolo11n"] { XCTAssertThrowsError(try profile(role: role).validate(role: role)) }
        XCTAssertThrowsError(try profile(dimension: 0).validate(role: "custom_encoder"))
        let p = try profile(dimension: 512)
        XCTAssertThrowsError(try p.normalize([Float](repeating: 0, count: 512)))
        XCTAssertThrowsError(try p.normalize([Float](repeating: .nan, count: 512)))
        XCTAssertThrowsError(try p.normalize([Float](repeating: 1, count: 768)))
    }
    func testPythonResizeDimensionsAndAspectLimit() throws {
        let p = try profile()
        for (w, h, ew, eh) in [(256, 256, 256, 256), (1, 1, 256, 256), (640, 480, 640, 480), (48, 80, 224, 352), (8000, 8000, 2880, 2880)] {
            let result = try p.dimensions(width: w, height: h)
            XCTAssertEqual(result.0, ew)
            XCTAssertEqual(result.1, eh)
        }
        XCTAssertThrowsError(try p.dimensions(width: 201, height: 1))
    }
    func testBicubicMatchesPillowReferencePixels() {
        let image = RGBImage(width: 3, height: 2, pixels: [255,0,0, 0,255,0, 0,0,255, 0,0,0, 255,255,255, 100,150,200])
        let expected: [UInt8] = [255,0,0,171,101,0,0,255,0,0,95,162,0,0,255,128,0,0,131,98,46,128,255,128,83,150,199,44,71,226,0,0,0,91,94,98,255,255,255,177,204,235,94,151,192]
        XCTAssertEqual(ImagePreprocessor.resize(image, width: 5, height: 3, bicubic: true).pixels, expected)
    }
    func testMissingFilesAndCorruptHashesAreRejected() throws {
        let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let p = try profile()
        XCTAssertThrowsError(try p.validateFiles(base, hashes: false, check: {}))
        for file in p.files { try Data([0]).write(to: base.appending(path: file.name)) }
        try p.validateFiles(base, hashes: false, check: {})
        XCTAssertThrowsError(try p.validateFiles(base, hashes: true, check: {}))
        XCTAssertThrowsError(try p.validateFiles(base, hashes: true, check: { throw CancellationError() }))
    }
    func testCatalogDiscoversAndRejectsProfilesWithoutModelCode() throws {
        let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let p = try profile()
        let target = base.appending(path: p.role)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try JSONEncoder().encode(p).write(to: target.appending(path: "profile.json"), options: .atomic)
        XCTAssertEqual(GGUFModelProfile.catalog(directory: base), [p])
        try Data("{}".utf8).write(to: target.appending(path: "profile.json"), options: .atomic)
        XCTAssertTrue(GGUFModelProfile.catalog(directory: base).isEmpty)
    }
    func testDynamicGGUFStreamContract() throws {
        let p = try profile()
        let config = StreamConfiguration(type: "configure", mode: "fifo", model_role: p.role)
        try config.validate(dynamicModels: [p.role: p.selectionKind])
        XCTAssertThrowsError(try config.validate())
    }
}
