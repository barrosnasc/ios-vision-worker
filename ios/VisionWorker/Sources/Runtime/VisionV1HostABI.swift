import Foundation
import CoreGraphics
import os
@_spi(Fuzzing) import WasmKit

enum VisionV1Error: Error, Sendable {
    case wasmTrap(String)
    case wasmTimeout
    case conservingResources
}

/// An image remains native for the lifetime of a call. Pixel bytes are never
/// placed in Wasm linear memory by the image functions.
struct VisionV1Image: @unchecked Sendable {
    let image: CGImage
    let format: String
    var orientation: Int = 1
}

struct VisionV1Dependencies: Sendable {
    var isCancelled: @Sendable () -> Bool = { false }
    var thermalState: @Sendable () -> Int32 = {
        switch ResourceMonitor.sample().thermal {
        case .nominal: 0
        case .fair: 1
        case .serious: 2
        case .critical: 3
        case .unknown: 4
        }
    }
    var now: @Sendable () -> Date = { Date() }
    var cropResize: @Sendable (CGImage, CGRect, Int, Int, Bool) throws -> CGImage = VisionV1ImageProcessor.cropResize
    var runYOLO: @Sendable (String, CGImage, Int, Float, Float, @escaping @Sendable () -> Bool) throws -> Data = { _, _, _, _, _, _ in
        throw VisionV1BackendError.unavailable
    }
    var runEmbedding: @Sendable (String, CGImage, Int, @escaping @Sendable () -> Bool) throws -> Data = { _, _, _, _ in
        throw VisionV1BackendError.unavailable
    }
    var encodeJXL: @Sendable (CGImage, Double, @escaping @Sendable () -> Bool) throws -> Data = { image, quality, cancelled in
        try RustJXLEncoder.encode(image, quality: quality, cancellation: PipelineCancellation(external: cancelled))
    }
    var log: @Sendable (Int32, String) -> Void = { _, message in
        Logger(subsystem: "br.com.visionworker", category: "wasm").info("\(message, privacy: .public)")
    }
    var scopeCreated: @Sendable (JobHandleScope) -> Void = { _ in }
    var entryReturned: @Sendable (Int32) -> Void = { _ in }
}

enum VisionV1BackendError: Error { case unavailable }

private enum VisionV1ImageProcessor {
    static func cropResize(_ image: CGImage, _ rect: CGRect, _ width: Int, _ height: Int, _ letterbox: Bool) throws -> CGImage {
        guard let crop = image.cropping(to: rect),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw VisionV1Error.wasmTrap("image_processing_failed")
        }
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        var target = CGRect(x: 0, y: 0, width: width, height: height)
        if letterbox {
            let scale = min(CGFloat(width) / CGFloat(crop.width), CGFloat(height) / CGFloat(crop.height))
            let w = CGFloat(crop.width) * scale, h = CGFloat(crop.height) * scale
            target = CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2, width: w, height: h)
        }
        context.draw(crop, in: target)
        guard let result = context.makeImage() else { throw VisionV1Error.wasmTrap("image_processing_failed") }
        return result
    }
}

private struct VisionV1Limits: ResourceLimiter {
    func limitMemoryGrowth(to desired: Int) throws -> Bool { desired <= 4 * 1_048_576 }
    func limitTableGrowth(to desired: Int) throws -> Bool { desired <= 1024 }
}

private final class VisionV1Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var value: Bool { lock.withLock { cancelled } }
}

/// Entry ABI: export memory and run(i32 initial_image_handle) -> i32.
/// Handle 0 means no image. host_write_output sets the returned bytes. A
/// callback during a Wasm start function cannot access the exported memory:
/// such callbacks receive invalid_memory until instantiation has completed.
struct VisionV1HostABI: Sendable {
    static let maximumPayloadBytes = 64 * 1024
    static let maximumLogBytes = 1024
    static let maximumImageSide = 4096
    static let maximumImagePixels = 16 * 1_048_576
    let dependencies: VisionV1Dependencies

    init(dependencies: VisionV1Dependencies = VisionV1Dependencies()) { self.dependencies = dependencies }

    private struct Request: @unchecked Sendable {
        let wasm: Data
        let payload: Data
        let image: VisionV1Image?
        let deadline: Date
        let entrypoint: String
        let cancellation: VisionV1Cancellation
    }

    func execute(wasm: Data, input: Data, image: VisionV1Image? = nil,
                 deadline: Date, entrypoint: String = "run") async throws -> Data {
        let cancellation = VisionV1Cancellation()
        let request = Request(wasm: wasm, payload: input, image: image, deadline: deadline, entrypoint: entrypoint, cancellation: cancellation)
        let task = Task.detached(priority: .utility) { try self.run(request) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { cancellation.cancel(); task.cancel() }
    }

    private func run(_ request: Request) throws -> Data {
        let scope = JobHandleScope()
        dependencies.scopeCreated(scope)
        let context = VisionV1Context(scope: scope, input: request.payload, deadline: request.deadline, dependencies: dependencies, cancellation: request.cancellation)
        defer { context.memory = nil; scope.close() }
        do {
            guard request.payload.count <= Self.maximumPayloadBytes,
                  request.wasm.count <= WasmModuleRegistry.maximumModuleBytes else {
                throw VisionV1Error.wasmTrap("input_too_large")
            }
            let imageHandle: Int32
            if let image = request.image {
                guard image.format.utf8.count <= 128 else { throw VisionV1Error.wasmTrap("invalid_image_format") }
                imageHandle = try scope.insert(.image(image.image))
                context.formats[imageHandle] = image.format
                context.orientations[imageHandle] = image.orientation
            } else { imageHandle = 0 }
            let module = try parseWasm(bytes: Array(request.wasm))
            let store = Store(engine: Engine())
            store.resourceLimiter = VisionV1Limits()
            let instance = try module.instantiate(store: store, imports: context.imports(store: store))
            context.memory = instance.exports[memory: "memory"]
            guard context.memory != nil, let entry = instance.exports[function: request.entrypoint],
                  entry.type.parameters == [.i32], entry.type.results == [.i32] else {
                throw VisionV1Error.wasmTrap("invalid_entrypoint")
            }
            guard case .i32(let guestStatus)? = try entry([.i32(UInt32(bitPattern: imageHandle))]).first else {
                throw VisionV1Error.wasmTrap("invalid_entry_result")
            }
            dependencies.entryReturned(Int32(bitPattern: guestStatus))
            if context.timedOut || context.cancelled() { throw VisionV1Error.wasmTimeout }
            if context.conserving { throw VisionV1Error.conservingResources }
            return context.output
        } catch {
            if context.timedOut || context.cancelled() { throw VisionV1Error.wasmTimeout }
            if let error = error as? VisionV1Error { throw error }
            throw VisionV1Error.wasmTrap(String(describing: error))
        }
    }
}

private final class VisionV1Context: @unchecked Sendable {
    // Negative ABI error values, returned in the i32 bit pattern.
    private static let invalidMemory: Int32 = -1
    private static let insufficientCapacity: Int32 = -2
    private static let invalidHandle: Int32 = -3
    private static let timeout: Int32 = -4
    private static let invalidArgument: Int32 = -6
    private static let backendFailed: Int32 = -7
    let scope: JobHandleScope
    let input: Data
    let deadline: Date
    let dependencies: VisionV1Dependencies
    private let cancellation: VisionV1Cancellation
    var memory: Memory?
    var output = Data()
    var formats: [Int32: String] = [:]
    var orientations: [Int32: Int] = [:]
    var timedOut = false
    var conserving = false

    init(scope: JobHandleScope, input: Data, deadline: Date, dependencies: VisionV1Dependencies, cancellation: VisionV1Cancellation) {
        self.scope = scope; self.input = input; self.deadline = deadline; self.dependencies = dependencies; self.cancellation = cancellation
    }
    func cancelled() -> Bool { cancellation.value || Task.isCancelled || dependencies.isCancelled() || dependencies.now() > deadline }
    private func ready() -> Bool {
        if timedOut || cancelled() { timedOut = true; return false }
        return true
    }
    private func resourcesReady() -> Bool {
        if dependencies.thermalState() >= 2 { conserving = true; return false }
        return true
    }
    private func result(_ value: Int32) -> [Value] { [.i32(UInt32(bitPattern: value))] }
    private func arg(_ args: [Value], _ index: Int) -> UInt32 {
        guard index < args.count, case .i32(let value) = args[index] else { return 0 }
        return value
    }
    private func floatArg(_ args: [Value], _ index: Int) -> Float? {
        guard index < args.count, case .f32(let raw) = args[index] else { return nil }
        let value: Any = raw
        if let bits = value as? UInt32 { return Float(bitPattern: bits) }
        if let bits = value as? Int32 { return Float(bitPattern: UInt32(bitPattern: bits)) }
        if let number = value as? Float { return number }
        return nil
    }
    private func modelName(_ args: [Value], _ pointer: Int, _ length: Int) -> String? {
        guard let bytes = read(arg(args, pointer), arg(args, length), limit: 64),
              let role = String(data: bytes, encoding: .utf8), !role.isEmpty else { return nil }
        return role
    }
    private func read(_ pointer: UInt32, _ count: UInt32, limit: Int) -> Data? {
        guard let memory, count <= UInt32(limit) else { return nil }
        let start = Int(pointer), length = Int(count), bytes = memory.data
        guard start <= bytes.count, length <= bytes.count - start else { return nil }
        return Data(bytes[start..<(start + length)])
    }
    private func write(_ data: Data, _ pointer: UInt32, _ capacity: UInt32) -> Int32 {
        guard Int32(bitPattern: capacity) >= 0 else { return Self.invalidMemory }
        guard data.count <= Int(capacity) else { return Self.insufficientCapacity }
        guard let memory else { return Self.invalidMemory }
        let start = Int(pointer)
        guard start <= memory.data.count, data.count <= memory.data.count - start else { return Self.invalidMemory }
        if !data.isEmpty {
            memory.withUnsafeMutableBufferPointer(offset: UInt(start), count: data.count) { target in
                data.withUnsafeBytes { target.copyMemory(from: $0) }
            }
        }
        return Int32(data.count)
    }
    func imports(store: Store) -> Imports {
        var imports = Imports()
        func define(_ name: String, _ params: [ValueType], _ results: [ValueType], _ body: @escaping @Sendable (Caller, [Value]) throws -> [Value]) {
            let function = Function(store: store, parameters: params, results: results) { caller, args in
                try body(caller, args)
            }
            imports.define(module: "vision_v1", name: name, function)
        }
        define("host_read_input", [.i32, .i32], [.i32]) { [self] _, args in
            guard ready() else { return result(Self.timeout) }
            return result(write(input, arg(args, 0), arg(args, 1)))
        }
        define("host_write_output", [.i32, .i32], [.i32]) { [self] _, args in
            guard ready() else { return result(Self.timeout) }
            guard let bytes = read(arg(args, 0), arg(args, 1), limit: VisionV1HostABI.maximumPayloadBytes) else { return result(Self.invalidMemory) }
            output = bytes
            return result(0)
        }
        define("host_log", [.i32, .i32, .i32], []) { [self] _, args in
            guard ready(), let bytes = read(arg(args, 1), arg(args, 2), limit: VisionV1HostABI.maximumLogBytes),
                  let message = String(data: bytes, encoding: .utf8) else { return [] }
            dependencies.log(Int32(bitPattern: arg(args, 0)), message)
            return []
        }
        define("host_image_info", [.i32, .i32, .i32], [.i32]) { [self] _, args in
            guard ready() else { return result(Self.timeout) }
            let handle = Int32(bitPattern: arg(args, 0))
            guard case .image(let image)? = scope.resource(for: handle) else { return result(Self.invalidHandle) }
            struct Info: Encodable { let width: Int; let height: Int; let format: String }
            guard let bytes = try? JSONEncoder().encode(Info(width: image.width, height: image.height, format: formats[handle] ?? "image/raw")) else { return result(Self.invalidArgument) }
            return result(write(bytes, arg(args, 1), arg(args, 2)))
        }
        define("host_crop_resize", Array(repeating: .i32, count: 8), [.i32]) { [self] _, args in
            guard ready() else { return result(Self.timeout) }
            let handle = Int32(bitPattern: arg(args, 0))
            guard case .image(let image)? = scope.resource(for: handle) else { return result(Self.invalidHandle) }
            let values = (1...6).map { Int(Int32(bitPattern: arg(args, $0))) }
            let x = values[0], y = values[1], w = values[2], h = values[3], tw = values[4], th = values[5]
            guard x >= 0, y >= 0, w > 0, h > 0, x <= image.width, y <= image.height,
                  w <= image.width - x, h <= image.height - y, tw > 0, th > 0,
                  tw <= VisionV1HostABI.maximumImageSide, th <= VisionV1HostABI.maximumImageSide,
                  tw * th <= VisionV1HostABI.maximumImagePixels, formats.count < 8,
                  arg(args, 7) <= 1 else { return result(Self.invalidArgument) }
            do {
                let transformed = try dependencies.cropResize(image, CGRect(x: x, y: y, width: w, height: h), tw, th, arg(args, 7) == 1)
                guard ready() else { return result(Self.timeout) }
                let newHandle = try scope.insert(.image(transformed))
                formats[newHandle] = "image/raw"
                orientations[newHandle] = 1
                return result(newHandle)
            } catch { return result(Self.invalidArgument) }
        }
        define("host_is_cancelled", [], [.i32]) { [self] _, _ in result(ready() ? 0 : 1) }
        define("host_thermal_state", [], [.i32]) { [self] _, _ in
            guard ready() else { return result(Self.timeout) }
            return result(dependencies.thermalState())
        }
        define("host_run_yolo", [.i32, .i32, .i32, .f32, .f32, .i32, .i32], [.i32]) { [self] _, args in
            guard ready() else { return result(Self.timeout) }
            guard resourcesReady() else { return result(Self.backendFailed) }
            guard let role = modelName(args, 0, 1), YOLOMetadata.roles.contains(role),
                  let confidence = floatArg(args, 3), let iou = floatArg(args, 4),
                  confidence.isFinite, iou.isFinite, (0...1).contains(confidence), (0...1).contains(iou) else { return result(Self.invalidArgument) }
            let handle = Int32(bitPattern: arg(args, 2))
            guard case .image(let image)? = scope.resource(for: handle) else { return result(Self.invalidHandle) }
            do {
                let bytes = try dependencies.runYOLO(role, image, orientations[handle] ?? 1, confidence, iou, { [self] in cancelled() })
                guard ready() else { return result(Self.timeout) }
                guard resourcesReady() else { return result(Self.backendFailed) }
                return result(write(bytes, arg(args, 5), arg(args, 6)))
            } catch let rejection as WorkerRejection {
                if rejection.code == "conserving" { conserving = true }
                return result(ready() ? Self.backendFailed : Self.timeout)
            } catch { return result(ready() ? Self.backendFailed : Self.timeout) }
        }
        define("host_run_embedding", [.i32, .i32, .i32, .i32, .i32], [.i32]) { [self] _, args in
            guard ready() else { return result(Self.timeout) }
            guard resourcesReady() else { return result(Self.backendFailed) }
            guard let role = modelName(args, 0, 1), ["siglip", "dino", "ccip"].contains(role) else { return result(Self.invalidArgument) }
            let handle = Int32(bitPattern: arg(args, 2))
            guard case .image(let image)? = scope.resource(for: handle) else { return result(Self.invalidHandle) }
            do {
                let bytes = try dependencies.runEmbedding(role, image, orientations[handle] ?? 1, { [self] in cancelled() })
                guard ready() else { return result(Self.timeout) }
                guard resourcesReady() else { return result(Self.backendFailed) }
                return result(write(bytes, arg(args, 3), arg(args, 4)))
            } catch let rejection as WorkerRejection {
                if rejection.code == "conserving" { conserving = true }
                return result(ready() ? Self.backendFailed : Self.timeout)
            } catch { return result(ready() ? Self.backendFailed : Self.timeout) }
        }
        define("host_encode_jxl", [.i32, .f32, .i32, .i32], [.i32]) { [self] _, args in
            guard ready() else { return result(Self.timeout) }
            guard resourcesReady() else { return result(Self.backendFailed) }
            guard let quality = floatArg(args, 1), quality.isFinite, (0...1).contains(quality) else { return result(Self.invalidArgument) }
            guard case .image(let image)? = scope.resource(for: Int32(bitPattern: arg(args, 0))) else { return result(Self.invalidHandle) }
            guard image.width > 0, image.height > 0,
                  image.width <= VisionV1HostABI.maximumImageSide, image.height <= VisionV1HostABI.maximumImageSide,
                  image.width <= VisionV1HostABI.maximumImagePixels / image.height else { return result(Self.invalidArgument) }
            do {
                let bytes = try dependencies.encodeJXL(image, Double(quality), { [self] in cancelled() })
                guard ready() else { return result(Self.timeout) }
                guard resourcesReady() else { return result(Self.backendFailed) }
                return result(write(bytes, arg(args, 2), arg(args, 3)))
            } catch { return result(ready() ? Self.backendFailed : Self.timeout) }
        }
        return imports
    }
}
