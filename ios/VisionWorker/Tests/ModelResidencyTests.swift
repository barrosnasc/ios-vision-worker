import XCTest
@testable import VisionWorker

@MainActor
final class ModelResidencyTests: XCTestCase {
    private let resources: @Sendable () -> ResourceSample = { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) }
    private var png: Data { Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC")! }
    private func pipeline() throws -> (CoreMLRunner, ImageIOPipeline) {
        let directory = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Fixtures", withExtension: nil))
        let missing = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let runner = CoreMLRunner(directory: directory, resources: resources)
        let wasm = MetadataWasmRuntime(localModule: missing, bundledModule: nil, localAnalysisModule: missing, bundledAnalysisModule: nil)
        return (runner, ImageIOPipeline(wasm: wasm, inference: runner))
    }
    func testLightModelsCoexistAndAlternationReusesBothResidents() async throws {
        let (runner, pipeline) = try pipeline()
        for role in ["vehicle_full", "plate_full3", "vehicle_full", "plate_full3"] {
            _ = try await pipeline.execute(imageData: png, waitMS: nil, selection: PipelineSelection.parse(models: role, steps: nil))
        }
        let observation = await runner.observation
        XCTAssertEqual(observation.activeModels, ["plate_full3", "vehicle_full"])
        XCTAssertEqual(observation.activeModel, "plate_full3")
        XCTAssertEqual(observation.slotMetrics.coldLoads, 2)
        XCTAssertEqual(observation.lastSlotAccess?.disposition, .reused)
        XCTAssertTrue(observation.evictionEvents.isEmpty)
        await runner.releaseActiveModel()
        let released = await runner.observation
        XCTAssertTrue(released.activeModels.isEmpty); XCTAssertNil(released.activeModel)
    }
    func testEveryEmbeddingEvictsAllLightResidentsAndRemainsExclusive() async throws {
        let (runner, pipeline) = try pipeline()
        for heavy in ["siglip", "dino", "ccip"] {
            for role in ["vehicle_full", "plate_full3", heavy] {
                _ = try await pipeline.execute(imageData: png, waitMS: nil, selection: PipelineSelection.parse(models: role, steps: nil))
            }
            let observation = await runner.observation
            XCTAssertEqual(observation.activeModels, [heavy])
            let evicted = observation.evictionEvents.filter { $0.disposition == .evicted }.map(\.model)
            XCTAssertTrue(evicted.contains("vehicle_full")); XCTAssertTrue(evicted.contains("plate_full3"))
        }
        await runner.releaseActiveModel()
    }
    func testCascadeStaysWithinPipelineAndKeepsBothModelsWarm() async throws {
        let (runner, pipeline) = try pipeline()
        var selection = try PipelineSelection.parse(models: "vehicle_full", steps: nil)
        selection.cascadeRole = "plate_full3"
        let first = try await pipeline.execute(imageData: png, waitMS: nil, selection: selection)
        XCTAssertEqual(first.inference?.executedModels, ["vehicle_full", "plate_full3"])
        XCTAssertEqual(first.inference?.cascadeDetections?.count, 1)
        let second = try await pipeline.execute(imageData: png, waitMS: nil, selection: selection)
        XCTAssertTrue(second.inference?.cacheEvents.allSatisfy { $0.disposition == .reused } == true)
        let observation = await runner.observation
        XCTAssertEqual(observation.slotMetrics.coldLoads, 2)
        XCTAssertEqual(observation.activeModels.count, 2)
        await runner.releaseActiveModel()
    }
    func testRawRGBAndPreletterboxedValidationUseSameInference() async throws {
        let (runner, pipeline) = try pipeline()
        var selection = try PipelineSelection.parse(models: "yolo11n", steps: nil)
        selection.rawRGB = true; selection.preletterboxed = true
        let result = try await pipeline.execute(imageData: Data(repeating: 127, count: 640 * 640 * 3), waitMS: nil, selection: selection)
        XCTAssertEqual(result.inference?.modelRole, "yolo11n")
        selection.rawRGB = false
        do {
            _ = try await pipeline.execute(imageData: png, waitMS: nil, selection: selection)
            XCTFail("A 1x1 image cannot claim 640x640 letterbox")
        } catch let failure as PipelineExecutionFailure {
            XCTAssertEqual((failure.cause as? StreamFailure)?.code, "invalid_letterbox_size")
            XCTAssertEqual(failure.image.width, 1)
        }
        await runner.releaseActiveModel()
    }
}
