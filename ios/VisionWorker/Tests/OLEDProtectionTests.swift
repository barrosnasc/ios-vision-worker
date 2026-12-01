import XCTest
import ImageIO
import CoreGraphics
@testable import VisionWorker

@MainActor
final class OLEDProtectionTests: XCTestCase {
    private var png: Data { Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC")! }

    func testInactivityThresholdAndInteractionReset() {
        var timer = InactivityTimer()
        timer.reset(at: 10)
        XCTAssertFalse(timer.expired(at: 129.999))
        XCTAssertTrue(timer.expired(at: 130))
        timer.reset(at: 129)
        XCTAssertFalse(timer.expired(at: 130))
        XCTAssertFalse(timer.expired(at: 248.999))
        XCTAssertTrue(timer.expired(at: 249))
    }

    func testAutomaticSleepAndGlobalInteractionRestoreDisplayAndPage() {
        var brightness: CGFloat = 0.65
        let state = AppState(readBrightness: { brightness }, writeBrightness: { brightness = $0 }, setIdleTimerDisabled: { _ in })
        state.selectPage(.network)
        state.wakeUp()
        let now = ProcessInfo.processInfo.systemUptime
        state.sleepIfInactive(at: now + 119)
        XCTAssertFalse(state.isSleepMode)
        state.sleepIfInactive(at: now + 121)
        XCTAssertTrue(state.isSleepMode)
        XCTAssertEqual(brightness, 0.12, accuracy: 0.0001)
        state.userInteracted(wake: false) // End of the touch that pressed Sleep must not wake it.
        XCTAssertTrue(state.isSleepMode)
        state.userInteracted()
        XCTAssertFalse(state.isSleepMode)
        XCTAssertEqual(state.uiPage, .network)
        XCTAssertEqual(brightness, 0.65, accuracy: 0.0001)
        state.sleepIfInactive(at: ProcessInfo.processInfo.systemUptime + 119)
        XCTAssertFalse(state.isSleepMode)
    }

    func testScreensaverBouncesInsideAvailableExtent() {
        XCTAssertEqual(ScreensaverMotion.coordinate(elapsed: 0, speed: 22, extent: 100), 50)
        XCTAssertEqual(ScreensaverMotion.coordinate(elapsed: 50 / 22, speed: 22, extent: 100), 100, accuracy: 0.001)
        XCTAssertEqual(ScreensaverMotion.coordinate(elapsed: 150 / 22, speed: 22, extent: 100), 0, accuracy: 0.001)
        for second in 0..<3600 {
            let value = ScreensaverMotion.coordinate(elapsed: Double(second), speed: 22, extent: 100)
            XCTAssertTrue((0...100).contains(value))
        }
        XCTAssertEqual(ScreensaverMotion.coordinate(elapsed: 10, speed: 22, extent: 0), 0)
    }

    func testPreviewDefaultsOffAndEvictsToEight() {
        let buffer = PreviewBuffer()
        buffer.capture(png, id: "off")
        XCTAssertEqual(buffer.count, 0)
        buffer.configure(enabled: true)
        for id in 0..<12 { buffer.capture(png, id: String(id)) }
        XCTAssertEqual(buffer.count, 8)
        XCTAssertNil(buffer.preview(for: "3"))
        XCTAssertNotNil(buffer.preview(for: "4"))
        buffer.capture(png, id: "11")
        buffer.capture(Data("invalid image".utf8), id: "invalid")
        XCTAssertEqual(buffer.count, 8)
    }

    func testPreviewSizeAndEXIFOrientationAreBounded() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1024, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let buffer = PreviewBuffer()
        buffer.configure(enabled: true)
        buffer.capture(data as Data, id: "oriented")
        let image = try XCTUnwrap(buffer.preview(for: "oriented")?.image)
        XCTAssertEqual(image.width, 128)
        XCTAssertEqual(image.height, 256)
        XCTAssertLessThanOrEqual(image.bytesPerRow * image.height, 256 * 256 * 4)
    }

    func testPreferencePersistenceDisableAndMemoryWarningClearPreviews() throws {
        let suite = "OLEDProtectionTests.\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let state = AppState(preferences: preferences, readBrightness: { 0.5 }, writeBrightness: { _ in }, setIdleTimerDisabled: { _ in })
        XCTAssertFalse(state.previewEnabled)
        state.previewEnabled = true
        state.sleepSpeed = 35
        XCTAssertTrue(AppState(preferences: preferences).previewEnabled)
        state.previews.capture(png, id: "first")
        XCTAssertEqual(state.previews.count, 1)
        state.memoryWarning()
        XCTAssertEqual(state.previews.count, 0)
        state.previews.capture(png, id: "second")
        state.previewEnabled = false
        XCTAssertEqual(state.previews.count, 0)
        state.previews.capture(png, id: "disabled")
        XCTAssertEqual(state.previews.count, 0)
        let restored = AppState(preferences: preferences)
        XCTAssertFalse(restored.previewEnabled)
        XCTAssertEqual(restored.sleepSpeed, 35)
    }

    func testPreviewCaptureDoesNotWriteApplicationFiles() throws {
        let fm = FileManager.default
        let roots = fm.urls(for: .documentDirectory, in: .userDomainMask) + fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        func files() -> Set<String> {
            Set(roots.flatMap { root in
                (fm.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).map(\.path)
            })
        }
        let before = files()
        let buffer = PreviewBuffer()
        buffer.configure(enabled: true)
        for id in 0..<10 { buffer.capture(png, id: String(id)) }
        buffer.clear()
        XCTAssertEqual(files(), before)
    }

    func testSlotMetricsDistinguishColdLoadsSwitchesAndReuse() {
        var metrics = SlotMetrics()
        metrics.loaded(model: "siglip", milliseconds: 12)
        XCTAssertEqual(metrics.switches, 0)
        for role in ["yolo11n", "siglip", "vehicle_full", "dino"] { metrics.loaded(model: role, milliseconds: 5) }
        XCTAssertEqual(metrics.switches, 4)
        XCTAssertEqual(metrics.coldLoads, 5)
        XCTAssertEqual(metrics.lastColdLoadMS, 5)
        XCTAssertTrue(metrics.thrashing)
        metrics.reused()
        XCTAssertFalse(metrics.thrashing)
        metrics.loaded(model: "dino", milliseconds: 8)
        XCTAssertEqual(metrics.switches, 4)
        XCTAssertEqual(metrics.coldLoads, 6)
    }

    func testEmptyHealthEncodesNullAndCompleteYOLOCatalog() async throws {
        let directory = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Fixtures", withExtension: nil))
        let resources: @Sendable () -> ResourceSample = { ResourceSample(thermal: .nominal, availableMemoryBytes: 2_000_000_000) }
        let runner = CoreMLRunner(directory: directory, resources: resources)
        let worker = WorkerService(pipeline: ImageIOPipeline(inference: runner), cache: runner, sampleResources: resources)
        // Only /health is exercised: pipeline predictions do not run here.
        let response = await PipelineRouter.route(HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data()), worker: worker)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertTrue(json["active_model"] is NSNull)
        let catalog = try XCTUnwrap(json["yolo_models"] as? [[String: Any]])
        XCTAssertEqual(Set(catalog.compactMap { $0["role"] as? String }), Set(YOLOMetadata.roles))
        XCTAssertTrue(catalog.allSatisfy { $0["installed"] as? Bool == true && $0["coreml_verified"] is Bool })
        let input = OLEDUIInput(snapshot: await worker.snapshot(), ipv4: "127.0.0.1", port: 8085, listenerState: "ready", page: .network)
        XCTAssertEqual(input.yoloModels.count, 3)
        XCTAssertNotNil(input.boundedData())
    }
}
