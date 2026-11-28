import XCTest
@testable import VisionWorker

@MainActor
final class OLEDUIRendererTests: XCTestCase {
    private func snapshot(accesses: [JobAccessTrace] = []) -> WorkerSnapshot {
        WorkerSnapshot(status: "ok", state: .busy, thermalState: .nominal,
                       availableMemoryMB: 1200, queueDepth: 1, activeModel: nil,
                       completedJobs: 4, failedJobs: 1, estimatedMS: 24.5,
                       confidence: "calibrated",
                       jobs: [JobObservation(jobID: UUID(), state: .running, queueWaitMS: 3, queueOrder: 0)],
                       recentAccesses: accesses)
    }

    func testSnapshotContainsNetworkOperationsAndAccessTransparency() async throws {
        let trace = JobAccessTrace(jobID: "AB12CD34", inputBytes: 1024, width: 640, height: 480,
                                   state: .completed, result: "validated", wasmModules: ["validate.wasm"],
                                   wasmStatus: "validated", durationMS: 18.2)
        let input = OLEDUIInput(snapshot: snapshot(accesses: [trace]), ipv4: "192.168.1.10", port: 8085,
                                listenerState: "ready")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any])
        XCTAssertEqual(json["endpoint"] as? String, "192.168.1.10:8085")
        XCTAssertEqual(json["listener_state"] as? String, "ready")
        XCTAssertEqual(json["port_configuration"] as? String, "Info.plist WorkerPort; padrão 8085")
        XCTAssertEqual(json["state"] as? String, "busy")
        XCTAssertEqual(json["confidence"] as? String, "calibrated")
        XCTAssertEqual(json["sleep_mode"] as? Bool, false)
        let accesses = try XCTUnwrap(json["recent_accesses"] as? [[String: Any]])
        XCTAssertEqual(accesses.first?["input_bytes"] as? Int, 1024)
        XCTAssertEqual(accesses.first?["width"] as? Int, 640)
        XCTAssertEqual(accesses.first?["wasm_modules"] as? [String], ["validate.wasm"])
    }

    func testSleepModeIsPublishedAsBoolean() throws {
        let input = OLEDUIInput(snapshot: snapshot(), ipv4: "192.168.1.10", port: 8085,
                                listenerState: "ready", sleepMode: true)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any])
        XCTAssertEqual(json["sleep_mode"] as? Bool, true)
    }

    func testAllPagesReceiveVersionNetworkAndTheLastEightCompleteAccesses() throws {
        let traces = (0..<10).map { index in
            JobAccessTrace(jobID: "JOB\(index)", inputBytes: index + 100, width: 640, height: 480,
                           state: .completed, result: "waited", wasmModules: ["wait.wasm"],
                           wasmStatus: "waited", durationMS: 18.2)
        }
        for page in OLEDPage.allCases {
            let input = OLEDUIInput(snapshot: snapshot(accesses: traces), ipv4: "192.0.2.10", port: 8085,
                                    listenerState: "ready", sleepMode: true, appVersion: "0.1.1 (7)",
                                    serverMessage: "HTTP ativo", page: page, accessPage: 1)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any])
            XCTAssertEqual(json["ui_page"] as? String, page.rawValue)
            XCTAssertEqual(json["access_page"] as? Int, 1)
            XCTAssertEqual(json["app_version"] as? String, "0.1.1 (7)")
            XCTAssertEqual(json["server_message"] as? String, "HTTP ativo")
            let accesses = try XCTUnwrap(json["recent_accesses"] as? [[String: Any]])
            XCTAssertEqual(accesses.count, 8)
            XCTAssertEqual(accesses.first?["job_id"] as? String, "JOB2")
            XCTAssertEqual(accesses.last?["job_id"] as? String, "JOB9")
            XCTAssertEqual(accesses.last?["duration_ms"] as? Double, 18.2)
            XCTAssertEqual(accesses.last?["state"] as? String, "completed")
            XCTAssertEqual(accesses.last?["result"] as? String, "waited")
            XCTAssertEqual(accesses.last?["wasm_status"] as? String, "waited")
        }
        let empty = OLEDUIInput(snapshot: snapshot(), ipv4: "192.0.2.10", port: 8085,
                                listenerState: "ready", accessPage: 99)
        XCTAssertEqual(empty.accessPage, 0)
        let bounded = OLEDUIInput(snapshot: snapshot(accesses: traces), ipv4: "192.0.2.10", port: 8085,
                                  listenerState: "ready", accessPage: 99)
        XCTAssertEqual(bounded.accessPage, 1)
    }

    func testPagingKeepsTheEightRowFourSectionLimits() throws {
        let row: [String: String] = ["label": "input", "value": "result", "tone": "normal"]
        func layout(rows: Int, sections: Int) throws -> Data {
            let groups = (0..<sections).map { index -> [String: Any] in
                ["title": "group \(index)", "rows": Array(repeating: row, count: index == 0 ? rows : 0)]
            }
            return try JSONSerialization.data(withJSONObject: ["sections": groups])
        }
        XCTAssertNotNil(OLEDLayout.decode(try layout(rows: 8, sections: 4)))
        XCTAssertNil(OLEDLayout.decode(try layout(rows: 9, sections: 4)))
        XCTAssertNil(OLEDLayout.decode(try layout(rows: 8, sections: 5)))
    }

    func testMetadataPagingAndTelemetryAreAdditiveAndBounded() throws {
        let request = JobRequestSummary(contentType: "image/png", inputBytes: 69, mode: "metadata",
                                        waitMS: 3, maxBudgetMS: 100, analysisModule: "analyze.wasm")
        let image = ImageMetadata(width: 640, height: 480, format: "public.png", frameCount: 1,
                                  orientation: 1, inputBytes: 69, hasAlpha: true, bitDepth: 8)
        let analysis = MetadataAnalysis(schemaVersion: 1, kind: "metadata", displayWidth: 640,
            displayHeight: 480, aspectRatio: "4:3", pixelCount: 307200, megapixels: 0.3072,
            flags: ["alpha"], pixelsSampled: false)
        let traces = (0..<64).map { index in
            JobAccessTrace(jobID: UUID().uuidString, inputBytes: 69, width: 640, height: 480,
                state: .completed, result: "analyzed", wasmModules: ["analyze.wasm"],
                wasmStatus: "analyzed", durationMS: Double(index), request: request, image: image, analysis: analysis)
        }
        var state = snapshot(accesses: traces)
        state.avgMS = 12.5
        state.latencySamples = 64
        state.usageSeries = (0..<30).map { UsagePoint(elapsedS: Double($0 * 2), usagePercent: 50,
            latencyMS: $0.isMultiple(of: 2) ? 12.5 : nil, availableMemoryMB: 1000, queueDepth: 0) }
        let input = OLEDUIInput(snapshot: state, ipv4: "192.0.2.10", port: 8085,
                                listenerState: "ready", page: .metadata, accessPage: 99)
        XCTAssertEqual(input.accessPage, 7)
        XCTAssertEqual(input.recentAccesses.count, 8)
        XCTAssertEqual(input.recentAccesses.last?.analysis?.pixelCount, 307200)
        let data = try JSONEncoder().encode(input)
        XCTAssertLessThanOrEqual(data.count, OLEDUIRenderer.maximumInputBytes)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["avg_ms"] as? Double, 12.5)
        XCTAssertEqual((json["usage_series"] as? [[String: Any]])?.count, 30)
        let latest = try XCTUnwrap((json["recent_accesses"] as? [[String: Any]])?.last)
        XCTAssertEqual((latest["request"] as? [String: Any])?["wait_ms"] as? Int, 3)
        XCTAssertEqual((latest["image"] as? [String: Any])?["frame_count"] as? Int, 1)
    }

    func testWasmMemoryABIProducesSectionsAndCancelControl() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wasm")
        defer { try? FileManager.default.removeItem(at: file) }
        let wasm = try XCTUnwrap(Data(base64Encoded:
            "AGFzbQEAAAABDAJgAX8Bf2ACf38BfgMDAgABBQQBAQJABx4DBm1lbW9yeQIABWFsbG9jAAAJcmVuZGVyX3VpAAEKFAIFAEGAIAsMAEKACEIghkKkAoQLC6wCAQBBgAgLpAJ7InRpdGxlIjoiVklTSU9OIC8gVEVMRU1FVFJZIiwic3VidGl0bGUiOiJTVEFUVVMgTElWRSIsInNob3dfY2FuY2VsX2J1dHRvbiI6dHJ1ZSwic2VjdGlvbnMiOlt7InRpdGxlIjoiTkVUV09SSyIsInJvd3MiOlt7ImxhYmVsIjoiSVAgLyBQT1JUIiwidmFsdWUiOiIxOTIuMTY4LjEuMTA6ODA4NSIsInRvbmUiOiJhY2NlbnQifV19LHsidGl0bGUiOiJBQ0NFU1MgLyBXQVNNIiwicm93cyI6W3sibGFiZWwiOiJMQVNUIiwidmFsdWUiOiJ2YWxpZGF0ZS53YXNtIFxcdTAwYjcgT0siLCJ0b25lIjoibm9ybWFsIn1dfV19"
        ))
        try wasm.write(to: file)
        let renderInput = OLEDUIInput(
            snapshot: snapshot(), ipv4: "192.168.1.10", port: 8085, listenerState: "ready", sleepMode: true
        )
        let rendered = await OLEDUIRenderer(moduleURL: file).render(renderInput)
        let layout = try XCTUnwrap(rendered)
        XCTAssertEqual(layout.title, "VISION / TELEMETRY")
        XCTAssertEqual(layout.sections?.count, 2)
        XCTAssertEqual(layout.sections?.first?.rows.first?.tone, .accent)
        XCTAssertTrue(layout.showCancelButton)
    }

    func testMissingModuleAndInvalidOutputFallBackToNative() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let input = OLEDUIInput(snapshot: snapshot(), ipv4: "sem rede", port: 8085, listenerState: "stopped")
        let missingResult = await OLEDUIRenderer(moduleURL: missing, bundledModule: nil).render(input)
        XCTAssertNil(missingResult)
        XCTAssertNil(OLEDLayout.decode(Data("not-json".utf8)))
        XCTAssertNil(OLEDLayout.decode(Data(#"{"rows":[{"label":"x","value":"y","tone":"neon"}]}"#.utf8)))
        let invalidModule = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wasm")
        defer { try? FileManager.default.removeItem(at: invalidModule) }
        try XCTUnwrap(Data(base64Encoded:
            "AGFzbQEAAAABDAJgAX8Bf2ACf38BfgMDAgABBQQBAQJABx4DBm1lbW9yeQIABWFsbG9jAAAJcmVuZGVyX3VpAAEKEwIFAEGAIAsLAEKACEIghkIIhAsLDwEAQYAICwhub3QtanNvbg=="
        )).write(to: invalidModule)
        let invalidResult = await OLEDUIRenderer(moduleURL: invalidModule).render(input)
        XCTAssertNil(invalidResult)
    }
}
