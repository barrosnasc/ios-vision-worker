import XCTest
@testable import VisionWorker

@MainActor
final class HUDOperationalTests: XCTestCase {
    private func trace(_ id: String) -> JobAccessTrace {
        JobAccessTrace(jobID: id, inputBytes: 100, width: 640, height: 480, state: .completed,
                       result: "analyzed", wasmModules: ["analyze.wasm"], wasmStatus: "analyzed", durationMS: 30)
    }
    func testCursorKeepsSelectedRecordsWhenNewJobsComplete() {
        let initial = (0..<8).map { trace("job\($0)") }
        var cursor = AccessCursor()
        cursor.pin(initial)
        let updated = initial + [trace("job8"), trace("job9")]
        XCTAssertEqual(cursor.window(updated).map(\.jobID), initial.map(\.jobID))
        cursor.followLatest()
        XCTAssertEqual(cursor.window(updated).first?.jobID, "job2")
        cursor.pin(initial)
        XCTAssertEqual(cursor.window(Array(updated.suffix(3))).map(\.jobID), ["job7"])
    }
    func testTelemetryRetainsRealBucketStartAndLowOccupancy() {
        var telemetry = WorkerTelemetry()
        telemetry.setBusy(true, now: 0)
        telemetry.setBusy(false, now: 10_000_000)
        telemetry.sample(now: 2_000_000_000, memoryMB: 1000, queueDepth: 0)
        telemetry.sample(now: 12_000_000_000, memoryMB: 1000, queueDepth: 0)
        XCTAssertEqual(telemetry.points.last?.intervalStartS, 2)
        XCTAssertEqual(telemetry.points.last?.elapsedS, 12)
        XCTAssertNil(telemetry.points.last?.latencyMS)
        XCTAssertEqual(TelemetrySparkline.render([0, 0.5, nil, 100], ceiling: 100), "▁▂·█")
    }
    func testDenseInputFitsABIAndPreservesSelectedDetailsAndMeasurements() throws {
        let selection = try PipelineSelection.parse(models: "siglip,dino,ccip,tagger", steps: nil)
        let request = JobRequestSummary(contentType: String(repeating: "x", count: 128), inputBytes: 4_000_000,
            mode: "coreml", waitMS: 100, maxBudgetMS: 100000, analysisModule: "analyze.wasm", models: selection.models, steps: selection.steps)
        let traces = (0..<8).map { index -> JobAccessTrace in
            var value = trace(UUID().uuidString)
            value.request = request
            value.image = ImageMetadata(width: 4000, height: 3000, format: "public.jpeg", frameCount: 1, inputBytes: 4_000_000, hasAlpha: false, bitDepth: 8)
            value.analysis = MetadataAnalysis(schemaVersion: 1, kind: "metadata", displayWidth: 4000, displayHeight: 3000, aspectRatio: "4:3", pixelCount: 12_000_000, megapixels: 12, flags: ["multi_frame", "oriented", "mirrored", "alpha", "extreme_aspect"], pixelsSampled: false)
            value.executedModels = selection.models
            value.queueWaitMS = 3; value.decodeMS = 5; value.loadMS = 7; value.inferMS = 11
            value.cacheEvents = selection.models.map { SlotAccess(model: $0, disposition: .switched) }
            value.profile = selection.profile
            return value
        }
        var snapshot = WorkerSnapshot(status: "ok", state: .busy, thermalState: .nominal, availableMemoryMB: 3000,
            queueDepth: 2, activeModel: "ccip", completedJobs: 3, failedJobs: 1, estimatedMS: 100,
            confidence: "calibrated", jobs: (0..<3).map { JobObservation(jobID: UUID(), state: .queued, queueWaitMS: 50,
                queueOrder: $0, request: request) }, recentAccesses: traces)
        snapshot.cancelledJobs = 9; snapshot.rejectedJobs = 17
        snapshot.usageSeries = (0..<30).map { UsagePoint(intervalStartS: Double($0 * 2), elapsedS: Double($0 * 2 + 2), usagePercent: 0.5,
            latencyMS: 100, availableMemoryMB: 3000, queueDepth: 2) }
        let input = OLEDUIInput(snapshot: snapshot, ipv4: "192.0.2.1", port: 8085, listenerState: "ready", page: .metadata)
        let encoded = try XCTUnwrap(input.boundedData())
        XCTAssertLessThanOrEqual(encoded.count, 16 * 1024)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let accesses = try XCTUnwrap(json["recent_accesses"] as? [[String: Any]])
        XCTAssertEqual(accesses.count, 8)
        XCTAssertNotNil(accesses.last?["image"])
        XCTAssertEqual(accesses.last?["infer_ms"] as? Double, 11)
        XCTAssertEqual(accesses.last?["profile"] as? String, selection.profile)
        XCTAssertEqual(HUDPresentation.success(input), "75% · 3/4 finalizados")
        for page in OLEDPage.allCases {
            let layout = HUDPresentation.layout(OLEDUIInput(snapshot: snapshot, ipv4: "192.0.2.1", port: 8085, listenerState: "ready", page: page))
            XCTAssertLessThanOrEqual(layout.sections?.count ?? 0, 4)
            XCTAssertLessThanOrEqual(layout.sections?.reduce(0) { $0 + $1.rows.count } ?? 0, 8)
        }
    }
    func testTypographyComesFromLayoutAndRejectsInvalidStyles() throws {
        let classic = try XCTUnwrap(OLEDLayout.decode(Data(#"{"title":"Resumo","typography":{"title":{"text_style":"large_title","design":"monospaced","weight":"light"},"page_title":{"text_style":"caption","tracking":3}}}"#.utf8)))
        XCTAssertEqual(classic.typography?.title?.textStyle, .largeTitle)
        XCTAssertEqual(classic.typography?.title?.design, .monospaced)
        XCTAssertEqual(classic.typography?.title?.weight, .light)
        XCTAssertEqual(classic.typography?.pageTitle?.tracking, 3)
        let alternative = try XCTUnwrap(OLEDLayout.decode(Data(#"{"title":"Resumo","typography":{"title":{"text_style":"title2","design":"serif","weight":"bold","tracking":1}}}"#.utf8)))
        XCTAssertEqual(alternative.typography?.title?.design, .serif)
        XCTAssertEqual(alternative.typography?.title?.weight, .bold)
        XCTAssertNotEqual(alternative.typography?.title, classic.typography?.title)
        let legacy = try XCTUnwrap(OLEDLayout.decode(Data(#"{"title":"Resumo"}"#.utf8)))
        XCTAssertNil(legacy.typography)
        for invalid in [
            #"{"title":"Resumo","typography":{"title":{"text_style":"unknown"}}}"#,
            #"{"title":"Resumo","typography":{"title":{"tracking":99}}}"#,
            #"{"title":"Resumo","typography":{"section_title":{"design":"unsupported"}}}"#
        ] { XCTAssertNil(OLEDLayout.decode(Data(invalid.utf8))) }
    }

    func testDiagnosticsDistinguishMissingAndInvalidWasm() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wasm")
        defer { try? FileManager.default.removeItem(at: file) }
        let snapshot = WorkerSnapshot(status: "ok", state: .idle, thermalState: .nominal, availableMemoryMB: 1000,
            queueDepth: 0, activeModel: nil, completedJobs: 0, failedJobs: 0, estimatedMS: nil, confidence: nil, jobs: [], recentAccesses: [])
        let renderer = OLEDUIRenderer(moduleURL: file, bundledModule: nil)
        let input = OLEDUIInput(snapshot: snapshot, ipv4: "192.0.2.1", port: 8085, listenerState: "ready")
        let missing = await renderer.renderDetailed(input)
        XCTAssertNil(missing.layout); XCTAssertEqual(missing.diagnostics.source, "nativo")
        try Data("invalid".utf8).write(to: file)
        let invalid = await renderer.renderDetailed(input)
        XCTAssertNil(invalid.layout); XCTAssertEqual(invalid.diagnostics.hash.count, 64)
        XCTAssertEqual(invalid.diagnostics.reason, "Wasm inválido")
    }
}
