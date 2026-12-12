import XCTest
@testable import VisionWorker

final class JobHandleScopeTests: XCTestCase {
    func testHandlesCanBeRemovedAndAreInvalidAfterClose() throws {
        let scope = JobHandleScope()
        let first = try scope.insert(.data(Data([1, 2])))
        let second = try scope.insert(.data(Data([3])))
        XCTAssertNotEqual(first, second)
        guard case .data(let bytes)? = scope.resource(for: first) else { return XCTFail("missing data") }
        XCTAssertEqual(bytes, Data([1, 2]))
        scope.remove(first)
        XCTAssertNil(scope.resource(for: first))
        scope.close()
        scope.close()
        XCTAssertNil(scope.resource(for: second))
        XCTAssertThrowsError(try scope.insert(.data(Data())))
    }

    func testScopeClosesOnSuccessAndThrowEvenWhenRetained() throws {
        var saved: JobHandleScope?
        let handle = try JobHandleScope.withScope { scope in
            saved = scope
            return try scope.insert(.data(Data([1])))
        }
        XCTAssertNil(saved?.resource(for: handle))

        enum Trap: Error { case test }
        var trappedHandle: Int32 = 0
        XCTAssertThrowsError(try JobHandleScope.withScope { scope in
            saved = scope
            trappedHandle = try scope.insert(.data(Data([2])))
            throw Trap.test
        })
        XCTAssertNil(saved?.resource(for: trappedHandle))
    }
}
