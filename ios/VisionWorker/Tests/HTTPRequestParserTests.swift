import XCTest
@testable import VisionWorker

final class HTTPRequestParserTests: XCTestCase {
    func testFragmentedBinaryBodyAndContinue() throws {
        var parser = HTTPRequestParser()
        let header = "POST /pipelines/run HTTP/1.1\r\nContent-Length: 4\r\nExpect: 100-continue\r\n\r\n"
        XCTAssertNil(try parser.append(Data(header.utf8)))
        XCTAssertTrue(parser.expectsContinue)
        XCTAssertNil(try parser.append(Data([0, 255])))
        let request = try XCTUnwrap(parser.append(Data([13, 10])))
        XCTAssertEqual(request.path, "/pipelines/run")
        XCTAssertEqual(request.body, Data([0, 255, 13, 10]))
    }

    func testIndividualCancelAllowsEmptyPOSTWithoutContentLength() throws {
        var parser = HTTPRequestParser()
        let request = try XCTUnwrap(parser.append(Data("POST /jobs/\(UUID())/cancel HTTP/1.1\r\n\r\n".utf8)))
        XCTAssertTrue(request.body.isEmpty)
        assertFailure("POST /jobs/cancel HTTP/1.1\r\n\r\n", 411)
    }

    func testRejectsAmbiguousLengthsAndChunked() {
        assertFailure("POST /pipelines/run HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n", 400)
        assertFailure("POST /pipelines/run HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", 501)
        assertFailure("POST /pipelines/run HTTP/1.1\r\n\r\n", 411)
        assertFailure("PUT /modules/ui HTTP/1.1\r\n\r\n", 411)
    }

    func testModuleRollbackAllowsEmptyPOSTWithoutContentLength() throws {
        var parser = HTTPRequestParser()
        let request = try XCTUnwrap(parser.append(Data("POST /modules/ui/rollback HTTP/1.1\r\n\r\n".utf8)))
        XCTAssertTrue(request.body.isEmpty)
    }

    func testPutAcceptsFragmentedBinaryBodyWithContentLength() throws {
        var parser = HTTPRequestParser()
        XCTAssertNil(try parser.append(Data("PUT /modules/ui HTTP/1.1\r\nContent-Length: 3\r\n\r\n".utf8)))
        let request = try XCTUnwrap(parser.append(Data([0, 255, 1])))
        XCTAssertEqual(request.method, "PUT")
        XCTAssertEqual(request.body, Data([0, 255, 1]))
    }

    func testRejectsOversizedInputBeforeReceivingBody() {
        assertFailure("POST /pipelines/run HTTP/1.1\r\nContent-Length: 12582913\r\n\r\n", 413)
        assertFailure(String(repeating: "x", count: 16_385), 431)
    }

    func testHealthContractIncludesNullModelAndEstimate() throws {
        let response = HTTPResponse.json(WorkerSnapshot(
            status: "ok", state: .idle, thermalState: .nominal, availableMemoryMB: 1_024,
            queueDepth: 0, activeModel: nil, completedJobs: 0, failedJobs: 0, estimatedMS: nil, confidence: nil,
            jobs: [], recentAccesses: []
        ))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual(object["supports_cancel"] as? Bool, true)
        XCTAssertTrue(object["active_model"] is NSNull)
        XCTAssertTrue(object["estimated_ms"] is NSNull)
        XCTAssertEqual((object["recent_accesses"] as? [Any])?.count, 0)
        XCTAssertEqual(object["available_memory_mb"] as? Double, 1_024)
    }

    func testStructuredRetryAfter() {
        let response = HTTPResponse.failure(503, code: "queue_full", message: "Ocupado", retryAfter: 5)
        let wire = String(decoding: response.wireData, as: UTF8.self)
        XCTAssertTrue(wire.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"))
        XCTAssertTrue(wire.contains("Retry-After: 5\r\n"))
        XCTAssertTrue(wire.contains("\"code\":\"queue_full\""))
    }

    private func assertFailure(_ text: String, _ status: Int) {
        var parser = HTTPRequestParser()
        XCTAssertThrowsError(try parser.append(Data(text.utf8))) { error in
            XCTAssertEqual((error as? HTTPFailure)?.status, status)
        }
    }
}
