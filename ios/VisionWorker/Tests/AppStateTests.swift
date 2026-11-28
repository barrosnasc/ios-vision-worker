import XCTest
@testable import VisionWorker

@MainActor
final class AppStateTests: XCTestCase {
    @MainActor
    private final class Display {
        var brightness: CGFloat = 0.73
        var idleTimerDisabled = false
        var brightnessWrites: [CGFloat] = []

        func makeState() -> AppState {
            AppState(
                readBrightness: { self.brightness },
                writeBrightness: { self.brightness = $0; self.brightnessWrites.append($0) },
                setIdleTimerDisabled: { self.idleTimerDisabled = $0 }
            )
        }
    }

    func testInitiallyAwakeDoesNotTouchSystemBrightness() {
        let display = Display()
        let state = display.makeState()
        XCTAssertFalse(state.isSleepMode)
        XCTAssertEqual(display.brightness, 0.73, accuracy: 0.0001)
        XCTAssertTrue(display.brightnessWrites.isEmpty)

        // Awake cleanup must not undo a brightness adjustment made by the user.
        display.brightness = 0.61
        state.wakeUp()
        state.restoreDisplay()
        XCTAssertEqual(display.brightness, 0.61, accuracy: 0.0001)
        XCTAssertTrue(display.brightnessWrites.isEmpty)
    }

    func testPanelNavigationDoesNotChangeSleepOrBrightness() {
        let display = Display()
        let state = display.makeState()
        state.enterSleepMode()
        for page in OLEDPage.allCases {
            state.selectPage(page)
            XCTAssertEqual(state.uiPage, page)
            XCTAssertTrue(state.isSleepMode)
            XCTAssertEqual(display.brightness, 0.12, accuracy: 0.0001)
        }
        state.selectAccessPage(99)
        XCTAssertEqual(state.accessPage, 0, "Sem histórico não há uma segunda página")
        state.wakeUp()
        XCTAssertEqual(display.brightness, 0.73, accuracy: 0.0001)
    }

    func testManualSleepAndWakeRestoreBrightnessOnceWithoutChangingIdleTimer() {
        let display = Display()
        let state = display.makeState()
        display.idleTimerDisabled = true
        state.enterSleepMode()
        XCTAssertTrue(state.isSleepMode)
        XCTAssertEqual(display.brightness, 0.12, accuracy: 0.0001)
        XCTAssertTrue(display.idleTimerDisabled)
        state.enterSleepMode() // Must not overwrite the saved brightness with 12%.
        state.wakeUp()
        XCTAssertFalse(state.isSleepMode)
        XCTAssertEqual(display.brightness, 0.73, accuracy: 0.0001)
        XCTAssertTrue(display.idleTimerDisabled)

        display.brightness = 0.42
        state.wakeUp()
        XCTAssertEqual(display.brightness, 0.42, accuracy: 0.0001)
        state.enterSleepMode()
        state.wakeUp()
        XCTAssertEqual(display.brightness, 0.42, accuracy: 0.0001)
    }

    func testSleepNeverRaisesAnAlreadyLowerBrightness() {
        let display = Display()
        display.brightness = 0.04
        let state = display.makeState()
        state.enterSleepMode()
        XCTAssertEqual(display.brightness, 0.04, accuracy: 0.0001)
        state.wakeUp()
        XCTAssertEqual(display.brightness, 0.04, accuracy: 0.0001)
    }

    func testInactiveOrTerminationCleanupWakesAndRestoresIdleTimer() {
        let display = Display()
        let state = display.makeState()
        display.idleTimerDisabled = true
        state.enterSleepMode()
        state.restoreDisplay() // Same synchronous cleanup used by scene/termination callbacks.
        XCTAssertFalse(state.isSleepMode)
        XCTAssertEqual(display.brightness, 0.73, accuracy: 0.0001)
        XCTAssertFalse(display.idleTimerDisabled)
        display.brightness = 0.55
        state.restoreDisplay()
        XCTAssertEqual(display.brightness, 0.55, accuracy: 0.0001)
    }

    func testStopRestoresBrightnessEvenWithoutAnActiveListener() async {
        let display = Display()
        let state = display.makeState()
        state.enterSleepMode()
        await state.stop()
        XCTAssertFalse(state.isSleepMode)
        XCTAssertEqual(display.brightness, 0.73, accuracy: 0.0001)
        XCTAssertFalse(display.idleTimerDisabled)
    }

    func testBrightnessGuardRunsOnlyDuringSleep() async throws {
        let display = Display()
        let state = display.makeState()
        defer { state.wakeUp() }
        state.enterSleepMode()
        display.brightness = 0.9
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertLessThanOrEqual(display.brightness, 0.12)
        state.wakeUp()
        XCTAssertEqual(display.brightness, 0.73, accuracy: 0.0001)
        display.brightness = 0.66
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(display.brightness, 0.66, accuracy: 0.0001)
    }
}
