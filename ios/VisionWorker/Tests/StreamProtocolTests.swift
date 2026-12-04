import XCTest
@testable import VisionWorker

final class StreamProtocolTests: XCTestCase {
    static func frame(_ id: UInt64, type: UInt8 = 1, flags: UInt8 = 0, format: UInt8 = 1,
                      metadata: Data = Data(), image: Data = Data([1])) -> Data {
        var bytes = Data([1, type, flags, format])
        for value in [id, UInt64(0x0102030405060708)] {
            for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((value >> shift) & 255)) }
        }
        bytes.append(UInt8(metadata.count >> 8)); bytes.append(UInt8(metadata.count & 255))
        bytes.append(contentsOf: [0, 0]); bytes.append(metadata)
        if type == 1 { bytes.append(image) }
        return bytes
    }
    func testBigEndianHeaderAndMetadata() throws {
        let metadata = Data(#"{"conf_threshold":0.7}"#.utf8)
        let parsed = try StreamFrame.parse(Self.frame(0xFEDCBA9876543210, flags: 3, metadata: metadata))
        XCTAssertEqual(parsed.id, 0xFEDCBA9876543210)
        XCTAssertEqual(parsed.sentAtMS, 0x0102030405060708)
        XCTAssertEqual(parsed.metadata, metadata)
        XCTAssertEqual(parsed.image, Data([1])); XCTAssertEqual(parsed.flags, 3)
    }
    func testRejectsTruncationVersionFormatReservedFlagsAndMetadata() throws {
        for count in 0..<24 { XCTAssertThrowsError(try StreamFrame.parse(Data(repeating: 0, count: count))) }
        for (index, byte) in [(0, UInt8(2)), (1, 3), (2, 8), (3, 0), (3, 5), (22, 1), (23, 1), (20, 1)] {
            var bad = Self.frame(1); bad[index] = byte
            XCTAssertThrowsError(try StreamFrame.parse(bad))
        }
        XCTAssertThrowsError(try StreamFrame.parse(Self.frame(1, metadata: Data("[1]".utf8))))
        XCTAssertThrowsError(try StreamFrame.parse(Self.frame(1, image: Data())))
    }
    func testPayloadLimitIncludesHeaderAndRawRGBSizeIsExact() throws {
        let exact = Self.frame(1, image: Data(repeating: 0, count: StreamFrame.maximumBytes - 24))
        XCTAssertEqual(try StreamFrame.parse(exact).image.count, StreamFrame.maximumBytes - 24)
        XCTAssertThrowsError(try StreamFrame.parse(exact + Data([0])))
        XCTAssertThrowsError(try StreamFrame.parse(Self.frame(1, format: 4)))
        XCTAssertEqual(try StreamFrame.parse(Self.frame(1, format: 4, image: Data(repeating: 0, count: 640 * 640 * 3))).format, 4)
        for format in UInt8(1)...4 {
            XCTAssertEqual(try StreamFrame.parse(Self.frame(1, type: 2, format: format)).type, 2)
        }
    }
    func testLatestKeepsFirstAndNewestAndCountsDrops() throws {
        var buffer = StreamBuffer(mode: "latest", capacity: 2)
        for id in UInt64(1)...4 { try buffer.offer(StreamFrame.parse(Self.frame(id))) }
        XCTAssertEqual(buffer.active?.id, 1); XCTAssertEqual(buffer.pending?.id, 4)
        XCTAssertEqual(buffer.credits, 0); XCTAssertEqual(buffer.takeDropped(), 2)
        XCTAssertEqual(buffer.takeDropped(), 0)
        buffer.finish(); XCTAssertEqual(buffer.active?.id, 4); XCTAssertEqual(buffer.credits, 1)
        buffer.finish(); XCTAssertEqual(buffer.credits, 2)
    }
    func testFIFOCreditsAndCancellationDoNotReleaseActive() throws {
        var buffer = StreamBuffer(mode: "fifo", capacity: 2)
        try buffer.offer(StreamFrame.parse(Self.frame(1)))
        try buffer.offer(StreamFrame.parse(Self.frame(2)))
        XCTAssertThrowsError(try buffer.offer(StreamFrame.parse(Self.frame(3))))
        XCTAssertFalse(buffer.cancelPending(1)); XCTAssertEqual(buffer.credits, 0)
        XCTAssertTrue(buffer.cancelPending(2)); XCTAssertEqual(buffer.credits, 1)
        XCTAssertEqual(buffer.active?.id, 1)
        try buffer.offer(StreamFrame.parse(Self.frame(3)))
        buffer.finish(); XCTAssertEqual(buffer.active?.id, 3)
        XCTAssertEqual(buffer.takeDropped(), 0)
        buffer.clear(); XCTAssertEqual(buffer.credits, 2)
    }
    func testConfigurationValidatesRolesThresholdsAndHardCreditLimit() throws {
        for role in ["vehicle_full", "plate_full3", "yolo11n", "siglip", "dino", "ccip"] {
            try StreamConfiguration(type: "configure", mode: "fifo", model_role: role).validate()
        }
        for config in [StreamConfiguration(type: "configure", mode: "fifo", model_role: "siglip", cascade_role: "plate_full3"),
                       .init(type: "configure", mode: "fifo", model_role: "dino", max_in_flight: 3),
                       .init(type: "configure", mode: "fifo", model_role: "ccip", max_in_flight: 0),
                       .init(type: "configure", mode: "latest", model_role: "plate_full3", conf_threshold: .nan)] {
            XCTAssertThrowsError(try config.validate())
        }
        let config = StreamConfiguration(type: "configure", mode: "latest", model_role: "vehicle_full", cascade_role: "plate_full3")
        try config.validate()
        let selection = try config.selection(for: StreamFrame.parse(Self.frame(1, metadata: Data(#"{"iou_threshold":0.2}"#.utf8))))
        XCTAssertEqual(selection.cascadeRole, "plate_full3"); XCTAssertEqual(selection.detectionOptions.iou, 0.2)
    }
    func testRFCUpgradeAndCoalescedFirstMessagePreserveHTTPParser() throws {
        let head = "GET /ws/stream HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
        var parser = HTTPRequestParser()
        let tail = Data([0x81, 0x80, 0, 0, 0, 0])
        let request = try XCTUnwrap(parser.append(Data(head.utf8) + tail))
        XCTAssertEqual(parser.upgradeRemainder, tail)
        XCTAssertTrue(String(decoding: try WebSocketCodec.upgrade(request), as: UTF8.self).contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))
        XCTAssertThrowsError(try WebSocketCodec.upgrade(HTTPRequest(method: "GET", path: "/ws/stream", headers: [:], body: Data())))
    }
    static func masked(_ opcode: UInt8, _ payload: Data, fin: Bool = true) -> Data {
        var bytes = WebSocketCodec.encode(opcode: opcode, payload: payload)
        if !fin { bytes[0] &= 0x7F }
        bytes[1] |= 0x80
        let offset = payload.count < 126 ? 2 : (payload.count <= 65_535 ? 4 : 10)
        bytes.insert(contentsOf: [1, 2, 3, 4], at: offset)
        for i in 0..<payload.count { bytes[offset + 4 + i] ^= UInt8(i % 4 + 1) }
        return bytes
    }
    func testMaskedFragmentationWithInterleavedPingAndPartialReads() throws {
        var codec = WebSocketCodec()
        let wire = Self.masked(2, Data([1, 2]), fin: false) + Self.masked(9, Data([7])) + Self.masked(0, Data([3, 4]))
        var messages: [WebSocketCodec.Message] = []
        for byte in wire {
            try codec.append(Data([byte]))
            while let message = try codec.next() { messages.append(message) }
        }
        XCTAssertEqual(messages.map(\.opcode), [9, 2])
        XCTAssertEqual(messages.last?.payload, Data([1, 2, 3, 4]))
    }
    func testTransportRejectsUnmaskedOversizedControlInvalidUTF8AndContinuation() throws {
        for wire in [Data([0x82, 0]), Self.masked(9, Data(repeating: 0, count: 126)),
                     Self.masked(1, Data([0xFF])), Self.masked(0, Data([0])),
                     Self.masked(8, Data([0]))] {
            var codec = WebSocketCodec(); try codec.append(wire)
            XCTAssertThrowsError(try codec.next())
        }
        var codec = WebSocketCodec()
        try codec.append(Data([0x82, 0xFF, 0, 0, 0, 0, 0, 0x80, 0, 1]))
        XCTAssertThrowsError(try codec.next(), "Reject excessive lengths before allocating payload")
    }
}
