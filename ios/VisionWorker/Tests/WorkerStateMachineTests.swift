import XCTest
@testable import VisionWorker

final class WorkerStateMachineTests: XCTestCase {
    func testThermalConservationOverridesBusyAndRecovers() {
        var machine = WorkerStateMachine()
        machine.update(sample: sample(.nominal, 2_048), isExecuting: true)
        XCTAssertEqual(machine.state, .busy)
        machine.update(sample: sample(.serious, 2_048), isExecuting: true)
        XCTAssertEqual(machine.state, .conserving)
        machine.update(sample: sample(.fair, 2_048), isExecuting: false)
        XCTAssertEqual(machine.state, .idle)
    }

    func testMemoryHysteresis() {
        var machine = WorkerStateMachine()
        machine.update(sample: sample(.nominal, 500), isExecuting: false)
        XCTAssertEqual(machine.state, .conserving)
        machine.update(sample: sample(.nominal, 700), isExecuting: false)
        XCTAssertEqual(machine.state, .conserving)
        machine.update(sample: sample(.nominal, 768), isExecuting: true)
        XCTAssertEqual(machine.state, .busy)
    }

    private func sample(_ thermal: ThermalLevel, _ megabytes: UInt64) -> ResourceSample {
        ResourceSample(thermal: thermal, availableMemoryBytes: megabytes * 1_048_576)
    }
}
