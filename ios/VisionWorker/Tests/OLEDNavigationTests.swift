import XCTest
@testable import VisionWorker

@MainActor
final class OLEDNavigationTests: XCTestCase {
    private var png: Data { Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC")! }
    private func trace(_ id: String) -> JobAccessTrace {
        JobAccessTrace(jobID: id, inputBytes: 100, width: 1, height: 1, state: .completed,
                       result: "analyzed", wasmModules: [], wasmStatus: "analyzed", durationMS: 1)
    }
    private func snapshot(_ ids: [String]) -> WorkerSnapshot {
        WorkerSnapshot(status: "ok", state: .idle, thermalState: .nominal, availableMemoryMB: 2000,
                       queueDepth: 0, activeModel: nil, completedJobs: ids.count, failedJobs: 0,
                       estimatedMS: nil, confidence: nil, jobs: [], recentAccesses: ids.map(trace))
    }
    private func state() -> AppState {
        AppState(readBrightness: { 0.5 }, writeBrightness: { _ in }, setIdleTimerDisabled: { _ in })
    }

    func testHUDRetainsLayoutBetweenPollsAndRejectsOldPage() {
        var store = HUDLayoutStore()
        store.begin(page: .overview)
        store.accept(OLEDLayout(title: "Stable", sections: []), page: .overview)
        for _ in 0..<10 { store.begin(page: .overview); XCTAssertEqual(store.layout?.title, "Stable") }
        store.begin(page: .queue)
        XCTAssertNil(store.layout)
        store.accept(OLEDLayout(title: "Old", sections: []), page: .overview)
        XCTAssertNil(store.layout)
        store.accept(OLEDLayout(title: "Queue", sections: []), page: .queue)
        XCTAssertEqual(store.layout?.title, "Queue")
        store.begin(page: .metadata, selection: "one")
        store.accept(OLEDLayout(title: "One", sections: []), page: .metadata)
        store.begin(page: .metadata, selection: "one")
        XCTAssertEqual(store.layout?.title, "One")
        store.begin(page: .metadata, selection: "two")
        XCTAssertNil(store.layout, "Changing the selected job must not show the previous job's metadata")
    }

    func testAccessOpensExactUUIDAndPreviewInDataWhileNewJobsFinish() {
        let state = state(), ids = (0..<8).map { _ in UUID().uuidString }
        state.receiveSnapshot(snapshot(ids))
        state.selectPage(.accesses)
        state.previews.configure(enabled: true)
        state.previews.capture(png, id: ids[2])
        state.openAccess(id: ids[2])
        XCTAssertEqual(state.uiPage, .metadata)
        XCTAssertEqual(state.selectedAccess?.jobID, ids[2])
        XCTAssertEqual(state.accessPage, 5)
        XCTAssertNotNil(state.previews.preview(for: state.selectedAccess!.jobID))
        state.receiveSnapshot(snapshot(ids + [UUID().uuidString]))
        XCTAssertEqual(state.selectedAccess?.jobID, ids[2])
        XCTAssertEqual(state.oledInput?.recentAccesses.reversed().dropFirst(state.accessPage).first?.jobID, ids[2])
        XCTAssertFalse(state.isSleepMode)
    }

    func testDataOpenedBeforeFirstRequestStartsShowingFirstAccess() {
        let state = state()
        state.receiveSnapshot(snapshot([]))
        state.selectPage(.metadata)
        XCTAssertNil(state.selectedAccess)
        state.receiveSnapshot(snapshot(["first"]))
        XCTAssertEqual(state.selectedAccess?.jobID, "first")
        XCTAssertEqual(state.oledInput?.recentAccesses.last?.jobID, "first")
        state.receiveSnapshot(snapshot(["first", "second"]))
        XCTAssertEqual(state.selectedAccess?.jobID, "second")
        state.openAccess(id: "first")
        XCTAssertEqual(state.selectedAccess?.jobID, "first")
        state.selectAccessPage(0)
        XCTAssertEqual(state.selectedAccess?.jobID, "second")
        XCTAssertTrue(state.followsLatestAccesses)
    }

    func testSelectionFollowsIdentityWhenPinnedHistoryShrinks() {
        let state = state(), ids = (0..<8).map { "job\($0)" }
        state.receiveSnapshot(snapshot(ids))
        state.selectPage(.accesses)
        state.openAccess(id: ids[5])
        state.receiveSnapshot(snapshot(Array(ids.suffix(3))))
        XCTAssertEqual(state.selectedAccess?.jobID, ids[5])
        XCTAssertEqual(state.accessPage, 2)
        state.receiveSnapshot(snapshot(["different"]))
        XCTAssertNil(state.selectedAccess)
        XCTAssertEqual(state.oledInput?.recentAccesses.count, 0, "Never substitute another job's details")
    }

    func testReturningToAccessesAndRecentButtonFollowsNewPreviews() {
        let state = state(), ids = (0..<8).map { "job\($0)" }
        state.receiveSnapshot(snapshot(ids))
        state.selectPage(.accesses)
        state.selectAccessPage(1)
        XCTAssertFalse(state.followsLatestAccesses)
        state.receiveSnapshot(snapshot(ids + ["new"]))
        state.openAccess(id: ids[1])
        XCTAssertEqual(state.selectedAccess?.jobID, ids[1])
        state.selectPage(.accesses)
        XCTAssertTrue(state.followsLatestAccesses)
        XCTAssertEqual(state.visibleAccesses.last?.jobID, "new")
        XCTAssertEqual(state.accessPage, 0)
    }

    func testPreparedPreviewSurvivesQueuedCancellationPruningUntilCommit() throws {
        let buffer = PreviewBuffer()
        buffer.configure(enabled: true)
        for index in 0..<8 { buffer.capture(png, id: "old\(index)") }
        let active = try XCTUnwrap(buffer.prepare(png))
        // A queued cancellation finishes while the active task is decoding.
        buffer.retain(ids: Set((1..<8).map { "old\($0)" } + ["cancelled"]))
        buffer.commit(active, id: "active")
        buffer.retain(ids: Set((2..<8).map { "old\($0)" } + ["cancelled", "active"]))
        XCTAssertNotNil(buffer.preview(for: "active"))
        XCTAssertLessThanOrEqual(buffer.count, 8)
    }

    func testPreparedPreviewCannotRepopulateAfterMemoryWarningOrDisable() throws {
        let buffer = PreviewBuffer()
        buffer.configure(enabled: true)
        let beforeWarning = try XCTUnwrap(buffer.prepare(png))
        buffer.clear()
        buffer.commit(beforeWarning, id: "stale")
        XCTAssertEqual(buffer.count, 0)
        let beforeDisable = try XCTUnwrap(buffer.prepare(png))
        buffer.configure(enabled: false)
        buffer.configure(enabled: true)
        buffer.commit(beforeDisable, id: "stale-again")
        XCTAssertEqual(buffer.count, 0)
        buffer.capture(png, id: "new")
        XCTAssertNotNil(buffer.preview(for: "new"))
    }

    func testSettingSamePreferenceDoesNotInvalidatePendingPreview() throws {
        let buffer = PreviewBuffer()
        buffer.configure(enabled: true)
        let capture = try XCTUnwrap(buffer.prepare(png))
        buffer.configure(enabled: true)
        buffer.commit(capture, id: "valid")
        XCTAssertNotNil(buffer.preview(for: "valid"))
    }
}
