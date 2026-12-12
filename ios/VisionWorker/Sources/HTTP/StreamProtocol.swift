import Foundation

struct StreamFailure: Error, Sendable {
    let code: String
    var retryable = false
}

struct StreamConfiguration: Codable, Sendable {
    let type: String
    let mode: String
    let model_role: String
    var cascade_role: String? = nil
    var conf_threshold: Double? = nil
    var iou_threshold: Double? = nil
    var max_in_flight: Int = 2

    func validate(dynamicSteps: Set<String> = [], dynamicModels: [String: String] = [:]) throws {
        guard type == "configure", ["latest", "fifo"].contains(mode),
              (["vehicle_full", "plate_full3", "yolo11n", "siglip", "dino", "ccip"].contains(model_role) || dynamicSteps.contains(model_role) || dynamicModels[model_role] == "yolo" || dynamicModels[model_role]?.hasPrefix("gguf_embedding:") == true),
              (1...2).contains(max_in_flight),
              cascade_role == nil || (YOLOMetadata.roles.contains(model_role) && YOLOMetadata.roles.contains(cascade_role!)) else {
            throw StreamFailure(code: "invalid_configuration")
        }
        if !YOLOMetadata.roles.contains(model_role) && dynamicModels[model_role] != "yolo", conf_threshold != nil || iou_threshold != nil {
            throw StreamFailure(code: "invalid_configuration")
        }
        try DetectionOptions(confidence: conf_threshold ?? 0.25, iou: iou_threshold ?? 0.45).validate()
    }
    func selection(for frame: StreamFrame, dynamicSteps: Set<String> = [], dynamicModels: [String: String] = [:]) throws -> PipelineSelection {
        var selection = try PipelineSelection.parse(models: model_role, steps: nil, dynamicSteps: dynamicSteps, dynamicModels: dynamicModels)
        selection.streamPipelineOnly = !selection.wasmSteps.isEmpty
        struct Overrides: Decodable { var conf_threshold: Double?; var iou_threshold: Double? }
        if !frame.metadata.isEmpty {
            let object = try JSONSerialization.jsonObject(with: frame.metadata) as? [String: Any] ?? [:]
            guard Set(object.keys).isSubset(of: ["conf_threshold", "iou_threshold"]),
                  object.isEmpty || YOLOMetadata.roles.contains(model_role) || dynamicModels[model_role] == "yolo" else { throw StreamFailure(code: "unsupported_override") }
        }
        let overrides = frame.metadata.isEmpty ? nil : try JSONDecoder().decode(Overrides.self, from: frame.metadata)
        selection.detectionOptions.confidence = overrides?.conf_threshold ?? conf_threshold ?? 0.25
        selection.detectionOptions.iou = overrides?.iou_threshold ?? iou_threshold ?? 0.45
        try selection.detectionOptions.validate()
        selection.cascadeRole = cascade_role
        selection.rawRGB = frame.format == 4
        selection.preletterboxed = frame.flags & 4 != 0
        return selection
    }
}

struct StreamFrame: Sendable {
    static let maximumBytes = 8_388_608
    let type: UInt8
    let flags: UInt8
    let format: UInt8
    let id: UInt64
    let sentAtMS: UInt64
    let metadata: Data
    let image: Data
    let receivedAt = DispatchTime.now().uptimeNanoseconds

    static func parse(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw StreamFailure(code: "frame_too_large") }
        guard data.count >= 24 else { throw StreamFailure(code: "truncated_frame") }
        let b = [UInt8](data.prefix(24))
        func integer(_ offset: Int, _ length: Int) -> UInt64 {
            b[offset..<(offset + length)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        guard b[0] == 1, [1, 2].contains(b[1]), b[2] & ~7 == 0,
              (1...4).contains(b[3]), integer(22, 2) == 0 else { throw StreamFailure(code: "invalid_header") }
        let metaLength = Int(integer(20, 2))
        guard data.count >= 24 + metaLength else { throw StreamFailure(code: "truncated_metadata") }
        let metadata = Data(data.dropFirst(24).prefix(metaLength))
        if !metadata.isEmpty {
            guard (try? JSONSerialization.jsonObject(with: metadata)) is [String: Any] else { throw StreamFailure(code: "invalid_metadata") }
        }
        let image = Data(data.dropFirst(24 + metaLength))
        guard b[1] == 2 ? (image.isEmpty && metadata.isEmpty) : !image.isEmpty else { throw StreamFailure(code: "invalid_payload") }
        if b[1] == 1, b[3] == 4, image.count != 640 * 640 * 3 { throw StreamFailure(code: "invalid_rgb_size") }
        return Self(type: b[1], flags: b[2], format: b[3], id: integer(4, 8), sentAtMS: integer(12, 8), metadata: metadata, image: image)
    }
}

/// Session-local prefetch only. The active frame is submitted to WorkerService;
/// replacing a pending frame never cancels or releases active native work.
struct StreamBuffer: Sendable {
    let mode: String
    let capacity: Int
    private(set) var active: StreamFrame?
    private(set) var pending: StreamFrame?
    private(set) var dropped = 0
    var credits: Int { max(0, capacity - (active == nil ? 0 : 1) - (pending == nil ? 0 : 1)) }
    mutating func offer(_ frame: StreamFrame) throws {
        guard active?.id != frame.id, pending?.id != frame.id else { throw StreamFailure(code: "duplicate_frame_id") }
        if active == nil { active = frame; return }
        if mode == "latest", capacity == 2 {
            if pending != nil { dropped += 1 }
            pending = frame
        } else {
            guard credits > 0 else { throw StreamFailure(code: "no_credits", retryable: true) }
            pending = frame
        }
    }
    mutating func cancelPending(_ id: UInt64) -> Bool {
        guard pending?.id == id else { return false }
        pending = nil; return true
    }
    mutating func finish() { active = pending; pending = nil }
    mutating func takeDropped() -> Int { let value = dropped; dropped = 0; return value }
    mutating func clear() { active = nil; pending = nil }
}
