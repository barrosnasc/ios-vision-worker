import Foundation
import CryptoKit

/// RFC 6455 transport, independent of inference and of Network.framework.
struct WebSocketCodec {
    struct Message { let opcode: UInt8; let payload: Data }
    private var buffer = Data()
    private var fragmented = Data()
    private var fragmentOpcode: UInt8?
    private var fragmentCount = 0

    static func upgrade(_ request: HTTPRequest) throws -> Data {
        let tokens = (request.headers["connection"] ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard request.method == "GET", request.path == "/ws/stream", request.body.isEmpty,
              !(request.headers["host"] ?? "").isEmpty,
              request.headers["upgrade"]?.lowercased() == "websocket", tokens.contains("upgrade"),
              request.headers["sec-websocket-version"] == "13",
              let key = request.headers["sec-websocket-key"], Data(base64Encoded: key)?.count == 16 else {
            throw StreamFailure(code: "invalid_websocket_upgrade")
        }
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        let accept = Data(digest).base64EncodedString()
        return Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8)
    }
    mutating func append(_ data: Data) throws {
        guard buffer.count + data.count <= StreamFrame.maximumBytes + 65_550 else { throw StreamFailure(code: "websocket_message_too_large") }
        buffer.append(data)
    }
    mutating func next() throws -> Message? {
        while buffer.count >= 2 {
            let fin = buffer[0] & 0x80 != 0, opcode = buffer[0] & 15
            guard buffer[0] & 0x70 == 0, buffer[1] & 0x80 != 0, [0, 1, 2, 8, 9, 10].contains(opcode) else {
                throw StreamFailure(code: "websocket_protocol_error")
            }
            var offset = 2
            let short = Int(buffer[1] & 127)
            var length = UInt64(short)
            if short >= 126 {
                let count = short == 126 ? 2 : 8
                guard buffer.count >= offset + count else { return nil }
                length = buffer[offset..<(offset + count)].reduce(0) { ($0 << 8) | UInt64($1) }
                offset += count
                guard length >= (short == 126 ? 126 : 65_536), length >> 63 == 0 else { throw StreamFailure(code: "websocket_protocol_error") }
            }
            let control = opcode >= 8
            guard !control || (fin && length <= 125) else { throw StreamFailure(code: "websocket_protocol_error") }
            guard length <= StreamFrame.maximumBytes,
                  control || length + UInt64(fragmented.count) <= StreamFrame.maximumBytes else { throw StreamFailure(code: "websocket_message_too_large") }
            if opcode == 1, length > 16_384 { throw StreamFailure(code: "configuration_too_large") }
            guard buffer.count >= offset + 4 + Int(length) else { return nil }
            let mask = Array(buffer[offset..<(offset + 4)])
            offset += 4
            var payload = Data(buffer[offset..<(offset + Int(length))])
            payload.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for index in 0..<bytes.count { bytes[index] ^= mask[index % 4] }
            }
            buffer = Data(buffer.dropFirst(offset + Int(length)))
            if control {
                if opcode == 8 {
                    guard payload.count != 1 else { throw StreamFailure(code: "websocket_protocol_error") }
                    if payload.count >= 2 {
                        let code = UInt16(payload[0]) << 8 | UInt16(payload[1])
                        guard (code >= 1000 && code <= 1014 && ![1004, 1005, 1006].contains(code)) || (3000...4999).contains(code),
                              String(data: payload.dropFirst(2), encoding: .utf8) != nil else { throw StreamFailure(code: "websocket_protocol_error") }
                    }
                }
                return Message(opcode: opcode, payload: payload)
            }
            if opcode == 0 {
                guard let original = fragmentOpcode else { throw StreamFailure(code: "websocket_protocol_error") }
                fragmentCount += 1
                guard fragmentCount <= 4096 else { throw StreamFailure(code: "too_many_fragments") }
                fragmented.append(payload)
                if original == 1, fragmented.count > 16_384 { throw StreamFailure(code: "configuration_too_large") }
                if fin {
                    payload = fragmented; fragmented = Data(); fragmentOpcode = nil; fragmentCount = 0
                    return try Self.message(original, payload)
                }
            } else {
                guard fragmentOpcode == nil else { throw StreamFailure(code: "websocket_protocol_error") }
                if fin { return try Self.message(opcode, payload) }
                fragmentOpcode = opcode; fragmented = payload; fragmentCount = 1
            }
        }
        return nil
    }
    private static func message(_ opcode: UInt8, _ payload: Data) throws -> Message {
        guard opcode != 1 || String(data: payload, encoding: .utf8) != nil else { throw StreamFailure(code: "invalid_utf8") }
        return Message(opcode: opcode, payload: payload)
    }
    static func encode(opcode: UInt8, payload: Data) -> Data {
        var result = Data([0x80 | opcode])
        if payload.count < 126 { result.append(UInt8(payload.count)) }
        else if payload.count <= 65_535 {
            result.append(126); result.append(UInt8(payload.count >> 8)); result.append(UInt8(payload.count & 255))
        } else {
            result.append(127)
            let value = UInt64(payload.count)
            for shift in stride(from: 56, through: 0, by: -8) { result.append(UInt8((value >> shift) & 255)) }
        }
        result.append(payload)
        return result
    }
}
