import Foundation

/// Checks the binary import section without instantiating the module or running
/// its start function. The host ABI exports functions only, not memory/tables.
enum VisionV1Imports {
    static let names: Set<String> = [
        "host_read_input", "host_write_output", "host_log", "host_image_info",
        "host_crop_resize", "host_run_yolo", "host_run_embedding", "host_encode_jxl",
        "host_is_cancelled", "host_thermal_state"
    ]

    static func validate(_ data: Data) throws {
        var reader = Reader(bytes: Array(data))
        guard try reader.take(8) == [0, 97, 115, 109, 1, 0, 0, 0] else {
            throw WasmRegistryError.invalidWasm
        }
        var sawImports = false
        while !reader.atEnd {
            let id = try reader.byte()
            let size = try reader.uint32()
            let section = try reader.take(Int(size))
            guard id == 2 else { continue }
            guard !sawImports else { throw WasmRegistryError.invalidWasm }
            sawImports = true
            var imports = Reader(bytes: section)
            let count = try imports.uint32()
            // Even the smallest function import requires four encoded bytes.
            guard UInt64(count) <= UInt64(section.count / 4) else { throw WasmRegistryError.invalidWasm }
            for _ in 0..<count {
                let namespace = try imports.string()
                let name = try imports.string()
                let kind = try imports.byte()
                guard namespace == "vision_v1", names.contains(name), kind == 0 else {
                    throw WasmRegistryError.unsupportedImport
                }
                _ = try imports.uint32() // function type index; WasmKit validates the module itself
            }
            guard imports.atEnd else { throw WasmRegistryError.invalidWasm }
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        private var position = 0
        init(bytes: [UInt8]) { self.bytes = bytes }
        var atEnd: Bool { position == bytes.count }

        mutating func byte() throws -> UInt8 {
            guard position < bytes.count else { throw WasmRegistryError.invalidWasm }
            defer { position += 1 }
            return bytes[position]
        }

        mutating func take(_ count: Int) throws -> [UInt8] {
            guard count >= 0, count <= bytes.count - position else { throw WasmRegistryError.invalidWasm }
            defer { position += count }
            return Array(bytes[position..<(position + count)])
        }

        mutating func uint32() throws -> UInt32 {
            var result: UInt32 = 0
            for index in 0..<5 {
                let value = try byte()
                guard index < 4 || value & 0xf0 == 0 else { throw WasmRegistryError.invalidWasm }
                result |= UInt32(value & 0x7f) << (index * 7)
                if value & 0x80 == 0 { return result }
            }
            throw WasmRegistryError.invalidWasm
        }

        mutating func string() throws -> String {
            let length = try uint32()
            guard let value = String(bytes: try take(Int(length)), encoding: .utf8) else {
                throw WasmRegistryError.invalidWasm
            }
            return value
        }
    }
}
