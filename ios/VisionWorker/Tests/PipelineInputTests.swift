import XCTest
@testable import VisionWorker

final class PipelineInputTests: XCTestCase {
    func testRawImageQueryKeepsCompatibilityAndThumbnailDefaults() throws {
        let request = HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "image/png"],
            body: Data([1, 2]), query: ["models": "dino", "steps": "dino,thumbnail"])
        let input = try PipelineInput.parse(request)
        XCTAssertEqual(input.data, request.body)
        XCTAssertEqual(input.selection.models, ["dino"])
        XCTAssertEqual(input.selection.thumbnailOptions, ThumbnailOptions())
    }
    func testJSONPayloadAndNumericOptions() throws {
        let request = HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "application/json; charset=utf-8"],
            body: Data(#"{"image_base64":"AQI=","steps":["thumbnail"],"thumb_max_size":320,"thumb_quality":0.7}"#.utf8))
        let input = try PipelineInput.parse(request)
        XCTAssertEqual(input.data, Data([1, 2]))
        XCTAssertEqual(input.selection.steps, ["thumbnail"])
        XCTAssertEqual(input.selection.models, [])
        XCTAssertEqual(input.selection.thumbnailOptions, ThumbnailOptions(maxSize: 320, quality: 0.7))
    }
    func testMultipartPreservesBinaryImageAndAcceptsJSONSteps() throws {
        let binary = Data([0, 255, 13, 10, 17]) + Data("\r\n--test-boundary-not-a-delimiter".utf8)
        var body = Data("--test-boundary\r\nContent-Disposition: form-data; name=\"image\"; filename=\"image.png\"\r\nContent-Type: image/png\r\n\r\n".utf8)
        body.append(binary)
        for (name, value) in [("steps", "[\"ccip\",\"thumbnail\"]"), ("thumb_max_size", "256"), ("thumb_quality", "0.95")] {
            body.append(Data("\r\n--test-boundary\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)".utf8))
        }
        body.append(Data("\r\n--test-boundary--\r\n".utf8))
        let input = try PipelineInput.parse(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "multipart/form-data; boundary=\"test-boundary\""], body: body))
        XCTAssertEqual(input.data, binary)
        XCTAssertEqual(input.contentType, "image/png")
        XCTAssertEqual(input.selection.models, ["ccip"])
        XCTAssertEqual(input.selection.steps, ["ccip", "thumbnail"])
        XCTAssertEqual(input.selection.thumbnailOptions, ThumbnailOptions(maxSize: 256, quality: 0.95))
        XCTAssertThrowsError(try PipelineInput.parse(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "multipart/form-data; boundary=test-boundary"], body: body.dropLast(10))))
    }
    func testJobIDFromHeaderQueryJSONAndMultipartAndGeneratedFallback() throws {
        let id = UUID()
        let header = HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "image/png", "x-job-id": id.uuidString], body: Data([1]))
        XCTAssertEqual(try PipelineInput.parse(header).jobID, id)
        var query = header
        query.query["job_id"] = id.uuidString.lowercased()
        XCTAssertEqual(try PipelineInput.parse(query).jobID, id)
        query = HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "image/png"],
            body: Data([1]), query: ["job_id": id.uuidString])
        XCTAssertEqual(try PipelineInput.parse(query).jobID, id)
        let json = try JSONSerialization.data(withJSONObject: ["job_id": id.uuidString, "image_base64": "AQ=="])
        XCTAssertEqual(try PipelineInput.parse(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "application/json"], body: json)).jobID, id)
        let form = "--b\r\nContent-Disposition: form-data; name=\"image\"; filename=\"f\"\r\n\r\nx\r\n--b\r\nContent-Disposition: form-data; name=\"job_id\"\r\n\r\n\(id)\r\n--b--\r\n"
        XCTAssertEqual(try PipelineInput.parse(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "multipart/form-data; boundary=b"], body: Data(form.utf8))).jobID, id)
        let automatic = HTTPRequest(method: "POST", path: "/pipelines/run", headers: ["content-type": "image/png"], body: Data([1]))
        XCTAssertNotEqual(try PipelineInput.parse(automatic).jobID, try PipelineInput.parse(automatic).jobID)
    }

    func testInvalidAndConflictingJobIDsAreRejected() {
        for fields in [["job_id": ""], ["job_id": "not-a-uuid"], ["job_id": UUID().uuidString]] {
            let request = HTTPRequest(method: "POST", path: "/pipelines/run",
                headers: ["content-type": "image/png", "x-job-id": UUID().uuidString], body: Data([1]), query: fields)
            XCTAssertThrowsError(try PipelineInput.parse(request)) { error in
                XCTAssertEqual((error as? InferenceError)?.code, "invalid_job_id")
            }
        }
    }

    func testInvalidOptionsAndAmbiguousPayloadsAreRejected() throws {
        for query in [["thumb_max_size": "0"], ["thumb_max_size": "4097"], ["thumb_max_size": "2.5"],
                      ["thumb_quality": "nan"], ["thumb_quality": "-0.01"], ["thumb_quality": "1.01"]] {
            XCTAssertThrowsError(try PipelineInput.parse(HTTPRequest(method: "POST", path: "/pipelines/run",
                headers: ["content-type": "image/png"], body: Data([1]), query: query)))
        }
        for body in [#"{"image_base64":"?","steps":["thumbnail"]}"#,
                     #"{"image_base64":"AQ==","steps":"thumbnail"}"#,
                     #"{"image_base64":"AQ==","steps":["thumbnail"],"thumb_max_size":2.5}"#] {
            XCTAssertThrowsError(try PipelineInput.parse(HTTPRequest(method: "POST", path: "/pipelines/run",
                headers: ["content-type": "application/json"], body: Data(body.utf8))))
        }
        XCTAssertThrowsError(try PipelineInput.parse(HTTPRequest(method: "POST", path: "/pipelines/run",
            headers: ["content-type": "application/json"], body: Data(#"{"image_base64":"AQ==","steps":["thumbnail"]}"#.utf8), query: ["steps": "dino"])))
    }
}
