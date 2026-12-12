import XCTest
import CoreGraphics
@testable import VisionWorker

private final class VisionScopeCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: JobHandleScope?
    private var status: Int32?
    func set(_ scope: JobHandleScope) { lock.withLock { stored = scope } }
    var scope: JobHandleScope? { lock.withLock { stored } }
    func setStatus(_ value: Int32) { lock.withLock { status = value } }
    var guestStatus: Int32? { lock.withLock { status } }
}

@MainActor
final class VisionV1HostABITests: XCTestCase {
    private func image() throws -> VisionV1Image {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 3, height: 2, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return VisionV1Image(image: try XCTUnwrap(context.makeImage()), format: "image/png")
    }
    private func wasm(_ base64: String) throws -> Data { try XCTUnwrap(Data(base64Encoded: base64)) }
    private func dependencies(_ captured: VisionScopeCapture) -> VisionV1Dependencies {
        var result = VisionV1Dependencies()
        result.scopeCreated = { captured.set($0) }
        result.entryReturned = { captured.setStatus($0) }
        return result
    }

    func testInputImageInfoOutputAndScopeCleanup() async throws {
        let fixture = try wasm("AGFzbQEAAAABEwNgAn9/AX9gA39/fwF/YAF/AX8CVwMJdmlzaW9uX3YxD2hvc3RfcmVhZF9pbnB1dAAACXZpc2lvbl92MQ9ob3N0X2ltYWdlX2luZm8AAQl2aXNpb25fdjERaG9zdF93cml0ZV9vdXRwdXQAAAMCAQIFAwEAAQcQAgZtZW1vcnkCAANydW4AAwo/AT0BAX9BAEEIEABBA0cEQAALQQAtAABB4QBHBEAACyAAQYACQYACEAEhASABQQBMBEAAC0GAAiABEAIaQQALACoEbmFtZQEUAwAEcmVhZAEEaW5mbwIFd3JpdGUCDQEDAgAFaW1hZ2UBAW4=")
        let capture = VisionScopeCapture()
        let runner = VisionV1HostABI(dependencies: dependencies(capture))
        let output = try await runner.execute(wasm: fixture, input: Data("abc".utf8), image: image(), deadline: Date().addingTimeInterval(10))
        let info = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        XCTAssertEqual(info["width"] as? Int, 3)
        XCTAssertEqual(info["height"] as? Int, 2)
        XCTAssertEqual(info["format"] as? String, "image/png")
        let scope = try XCTUnwrap(capture.scope)
        XCTAssertNil(scope.resource(for: 1))
        XCTAssertThrowsError(try scope.insert(.data(Data())))
    }

    func testTrapClosesInputAndCroppedHandles() async throws {
        let fixture = try wasm("AGFzbQEAAAABEgJgCH9/f39/f39/AX9gAX8BfwIeAQl2aXNpb25fdjEQaG9zdF9jcm9wX3Jlc2l6ZQAAAwIBAQUDAQABBxACBm1lbW9yeQIAA3J1bgABCiABHgAgAEEAQQBBAUEBQQJBAkEAEABBAEwEQEEADwsACwAaBG5hbWUBBwEABGNyb3ACCgEBAQAFaW1hZ2U=")
        let capture = VisionScopeCapture()
        let runner = VisionV1HostABI(dependencies: dependencies(capture))
        do {
            _ = try await runner.execute(wasm: fixture, input: Data(), image: image(), deadline: Date().addingTimeInterval(10))
            XCTFail("expected wasm trap")
        } catch VisionV1Error.wasmTrap(_) {} catch { XCTFail("unexpected \(error)") }
        let scope = try XCTUnwrap(capture.scope)
        XCTAssertNil(scope.resource(for: 1)); XCTAssertNil(scope.resource(for: 2))
        XCTAssertThrowsError(try scope.insert(.data(Data())))
    }

    func testExpiredAndCancelledCallsReturnTimeout() async throws {
        let fixture = try wasm("AGFzbQEAAAABEANgAAF/YAJ/fwF/YAF/AX8COwIJdmlzaW9uX3YxEWhvc3RfaXNfY2FuY2VsbGVkAAAJdmlzaW9uX3YxD2hvc3RfcmVhZF9pbnB1dAABAwIBAgUDAQABBxACBm1lbW9yeQIAA3J1bgACChwBGgAQAEEBRwRAAAtBAEEIEAFBfEcEQAALQQALABYEbmFtZQEPAgAGY2FuY2VsAQRyZWFk")
        for cancelled in [false, true] {
            let capture = VisionScopeCapture()
            var deps = dependencies(capture)
            deps.now = { Date(timeIntervalSince1970: 100) }
            deps.isCancelled = { cancelled }
            let deadline = Date(timeIntervalSince1970: cancelled ? 200 : 99)
            do {
                _ = try await VisionV1HostABI(dependencies: deps).execute(wasm: fixture, input: Data(), deadline: deadline)
                XCTFail("expected timeout")
            } catch VisionV1Error.wasmTimeout {} catch { XCTFail("unexpected \(error)") }
            XCTAssertEqual(capture.guestStatus, 0, "guest verified both cooperative return values")
            let scope = try XCTUnwrap(capture.scope)
            XCTAssertThrowsError(try scope.insert(.data(Data())))
        }
    }

    func testOutOfBoundsAndInsufficientCapacityReturnNegativeErrors() async throws {
        let fixture = try wasm("AGFzbQEAAAABDAJgAn9/AX9gAX8BfwI7Agl2aXNpb25fdjEPaG9zdF9yZWFkX2lucHV0AAAJdmlzaW9uX3YxEWhvc3Rfd3JpdGVfb3V0cHV0AAADAgEBBQMBAAEHEAIGbWVtb3J5AgADcnVuAAIKOwE5AEEAQX9BBBAANgIAQQRBAEEBEAA2AgBBCEH//wNBAhABNgIAQQxBAEF/EAA2AgBBAEEQEAEaQQALABUEbmFtZQEOAgAEcmVhZAEFd3JpdGU=")
        let output = try await VisionV1HostABI().execute(wasm: fixture, input: Data("abc".utf8), deadline: Date().addingTimeInterval(10))
        XCTAssertEqual(Array(output), [255, 255, 255, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255])
    }

    func testCropResizeProducesNativeImageHandle() async throws {
        let fixture = try wasm("AGFzbQEAAAABHwRgCH9/f39/f39/AX9gA39/fwF/YAJ/fwF/YAF/AX8CWAMJdmlzaW9uX3YxEGhvc3RfY3JvcF9yZXNpemUAAAl2aXNpb25fdjEPaG9zdF9pbWFnZV9pbmZvAAEJdmlzaW9uX3YxEWhvc3Rfd3JpdGVfb3V0cHV0AAIDAgEDBQMBAAEHEAIGbWVtb3J5AgADcnVuAAMKLgEsAQJ/IABBAEEAQQFBAUEEQQJBARAAIQEgAUEAQYACEAEhAkEAIAIQAhpBAAsALQRuYW1lARQDAARjcm9wAQRpbmZvAgV3cml0ZQIQAQMDAAVpbWFnZQEBaAIBbg==")
        let output = try await VisionV1HostABI().execute(wasm: fixture, input: Data(), image: image(), deadline: Date().addingTimeInterval(10))
        let info = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        XCTAssertEqual(info["width"] as? Int, 4)
        XCTAssertEqual(info["height"] as? Int, 2)
        XCTAssertEqual(info["format"] as? String, "image/raw")
    }

    func testThermalStateIsInjected() async throws {
        let fixture = try wasm("AGFzbQEAAAABEANgAAF/YAJ/fwF/YAF/AX8CPgIJdmlzaW9uX3YxEmhvc3RfdGhlcm1hbF9zdGF0ZQAACXZpc2lvbl92MRFob3N0X3dyaXRlX291dHB1dAABAwIBAgUDAQABBxACBm1lbW9yeQIAA3J1bgACChQBEgBBABAANgIAQQBBBBABGkEACwAYBG5hbWUBEQIAB3RoZXJtYWwBBXdyaXRl")
        var deps = VisionV1Dependencies()
        deps.thermalState = { 3 }
        let output = try await VisionV1HostABI(dependencies: deps).execute(wasm: fixture, input: Data(), deadline: Date().addingTimeInterval(10))
        XCTAssertEqual(Array(output), [3, 0, 0, 0])
    }

    func testBackendImportsRejectInvalidArguments() async throws {
        let fixture = try wasm("AGFzbQEAAAABKAVgB39/f319f38Bf2AFf39/f38Bf2AEf31/fwF/YAJ/fwF/YAF/AX8CdAQJdmlzaW9uX3YxDWhvc3RfcnVuX3lvbG8AAAl2aXNpb25fdjESaG9zdF9ydW5fZW1iZWRkaW5nAAEJdmlzaW9uX3YxD2hvc3RfZW5jb2RlX2p4bAACCXZpc2lvbl92MRFob3N0X3dyaXRlX291dHB1dAADAwIBBAUDAQABBxACBm1lbW9yeQIAA3J1bgAECksBSQBBAEEAQQBBAEMAAAAAQwAAAABBAEEAEAA2AgBBBEEAQQBBAEEAQQAQATYCAEEIQQBDAAAAAEEAQQAQAjYCAEEAQQwQAxpBAAsAFgRuYW1lAQ8EAAF5AQFlAgFqAwNvdXQ=")
        let output = try await VisionV1HostABI().execute(wasm: fixture, input: Data(), deadline: Date().addingTimeInterval(10))
        XCTAssertEqual(Array(output), [250, 255, 255, 255, 250, 255, 255, 255, 253, 255, 255, 255])
    }

    func testNativeBackendsAreInvokedThroughImageHandles() async throws {
        let fixture = try wasm("AGFzbQEAAAABKAVgB39/f319f38Bf2AFf39/f38Bf2AEf31/fwF/YAJ/fwF/YAF/AX8CdAQJdmlzaW9uX3YxDWhvc3RfcnVuX3lvbG8AAAl2aXNpb25fdjESaG9zdF9ydW5fZW1iZWRkaW5nAAEJdmlzaW9uX3YxD2hvc3RfZW5jb2RlX2p4bAACCXZpc2lvbl92MRFob3N0X3dyaXRlX291dHB1dAADAwIBBAUDAQABBxACBm1lbW9yeQIAA3J1bgAEClUBUwBBAEEHIABDAACAPkMAAAA/QeQAQQIQAEECRwRAAAtBB0EGIABB5gBBAhABQQJHBEAACyAAQwAAQD9B6ABBAhACQQJHBEAAC0HkAEEGEAMaQQALCxMBAEEACw15b2xvMTFuc2lnbGlwAB4EbmFtZQEPBAABeQEBZQIBagMDb3V0AgYBBAEAAWg=")
        let capture = VisionScopeCapture()
        var deps = dependencies(capture)
        deps.runYOLO = { role, image, _, confidence, iou, cancelled in
            guard role == "yolo11n", image.width == 3, confidence == 0.25, iou == 0.5, !cancelled() else { throw VisionV1BackendError.unavailable }
            return Data([17, 18])
        }
        deps.runEmbedding = { role, image, _, cancelled in
            guard role == "siglip", image.height == 2, !cancelled() else { throw VisionV1BackendError.unavailable }
            return Data([33, 34])
        }
        deps.encodeJXL = { image, quality, cancelled in
            guard image.width == 3, quality == 0.75, !cancelled() else { throw VisionV1BackendError.unavailable }
            return Data([49, 50])
        }
        let output = try await VisionV1HostABI(dependencies: deps).execute(wasm: fixture, input: Data(), image: image(), deadline: Date().addingTimeInterval(10))
        XCTAssertEqual(Array(output), [17, 18, 33, 34, 49, 50])
        let scope = try XCTUnwrap(capture.scope)
        XCTAssertNil(scope.resource(for: 1))
    }

    func testBackendOutputCapacityAndDeadline() async throws {
        let fixture = try wasm("AGFzbQEAAAABKAVgB39/f319f38Bf2AFf39/f38Bf2AEf31/fwF/YAJ/fwF/YAF/AX8CdAQJdmlzaW9uX3YxDWhvc3RfcnVuX3lvbG8AAAl2aXNpb25fdjESaG9zdF9ydW5fZW1iZWRkaW5nAAEJdmlzaW9uX3YxD2hvc3RfZW5jb2RlX2p4bAACCXZpc2lvbl92MRFob3N0X3dyaXRlX291dHB1dAADAwIBBAUDAQABBxACBm1lbW9yeQIAA3J1bgAECk4BTABBIEEAQQcgAEMAAIA+QwAAAD9B5ABBARAANgIAQSRBB0EGIABB5gBBARABNgIAQSggAEMAAEA/QegAQQEQAjYCAEEgQQwQAxpBAAsLEwEAQQALDXlvbG8xMW5zaWdsaXAAHgRuYW1lAQ8EAAF5AQFlAgFqAwNvdXQCBgEEAQABaA==")
        let capture = VisionScopeCapture()
        var deps = dependencies(capture)
        deps.runYOLO = { _, _, _, _, _, _ in Data([1, 2]) }
        deps.runEmbedding = { _, _, _, _ in Data([1, 2]) }
        deps.encodeJXL = { _, _, _ in Data([1, 2]) }
        let result = try await VisionV1HostABI(dependencies: deps).execute(wasm: fixture, input: Data(), image: image(), deadline: Date().addingTimeInterval(10))
        XCTAssertEqual(Array(result), [254, 255, 255, 255, 254, 255, 255, 255, 254, 255, 255, 255])
        deps.now = { Date(timeIntervalSince1970: 2) }
        do {
            _ = try await VisionV1HostABI(dependencies: deps).execute(wasm: fixture, input: Data(), image: image(), deadline: Date(timeIntervalSince1970: 1))
            XCTFail("expected timeout")
        } catch VisionV1Error.wasmTimeout {} catch { XCTFail("unexpected \(error)") }
        let scope = try XCTUnwrap(capture.scope)
        XCTAssertNil(scope.resource(for: 1))
    }
}
