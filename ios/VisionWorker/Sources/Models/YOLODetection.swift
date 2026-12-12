import Foundation
import CoreML

struct DetectionOptions: Codable, Equatable, Sendable {
    enum Compute: String, Codable, Sendable {
        case cpuOnly = "cpu_only", cpuGPU = "cpu_gpu", cpuNE = "cpu_ne", all
        var units: MLComputeUnits {
            switch self { case .cpuOnly: .cpuOnly; case .cpuGPU: .cpuAndGPU; case .cpuNE: .cpuAndNeuralEngine; case .all: .all }
        }
    }
    var confidence: Double = 0.25
    var iou: Double = 0.45
    var classAgnostic: Bool = false
    var compute: Compute = .cpuOnly
    var fallbackCPU: Bool = true
    // A cached CPU-only fallback must not satisfy a later request that forbids
    // fallback. These are allowed-unit configurations, not measured hardware use.
    func acceptsCachedCompute(_ units: Compute) -> Bool {
        units == compute || (fallbackCPU && units == .cpuOnly)
    }
    func validate() throws {
        guard confidence.isFinite, iou.isFinite, (0...1).contains(confidence), (0...1).contains(iou) else {
            throw InferenceError(code: "invalid_detection_options", message: "conf_threshold/iou_threshold devem estar entre 0 e 1.", status: 400)
        }
    }
}

struct YOLOMetadata: Codable, Sendable {
    static let roles = ["yolo11n", "vehicle_full", "plate_full3"]
    let schema: Int
    let role: String
    let inputSize: [Int]
    let inputShape: [Int]
    let outputShape: [Int]
    let classNames: [String]
    let nmsEmbedded: Bool
    let inputName: String
    let outputName: String
    let format: String
    let computePrecision: String
    let minimumDeploymentTarget: String
    let ioDtype: String
    let coremlVerified: Bool
    let simulationPassed: Bool
    var packageSHA256: String? = nil
    var status: String { coremlVerified ? "verified" : (simulationPassed ? "unverified_simulation_passed" : "unverified_simulation_failed") }
    enum CodingKeys: String, CodingKey {
        case packageSHA256 = "package_sha256"
        case schema, role, format
        case inputSize = "input_size", inputShape = "input_shape", outputShape = "output_shape"
        case classNames = "class_names", nmsEmbedded = "nms_embedded", inputName = "input_name", outputName = "output_name"
        case computePrecision = "compute_precision", minimumDeploymentTarget = "minimum_deployment_target", ioDtype = "io_dtype"
        case coremlVerified = "coreml_verified", simulationPassed = "simulation_passed"
    }
    func validate(role expected: String) throws {
        let count = ["yolo11n": 80, "vehicle_full": 4, "plate_full3": 1][expected] ?? classNames.count
        guard schema == 1, role == expected, (1...80).contains(count), count == classNames.count, inputSize == [640, 640],
              inputShape == [1, 3, 640, 640], outputShape == [1, 4 + classNames.count, 8400],
              !nmsEmbedded, inputName == "image_tensor", outputName == "detections", format == "mlprogram",
              computePrecision == "FLOAT16", minimumDeploymentTarget == "iOS18", ioDtype == "float32",
              Set(classNames).count == classNames.count, classNames.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }),
              role != "vehicle_full" || classNames == ["car", "motorcycle", "bus", "truck"],
              role != "plate_full3" || classNames == ["plate"] else {
            throw InferenceError(code: "invalid_model_metadata", message: "Contrato YOLO incompatível: \(expected).")
        }
    }
    static func read(directory: URL, role: String) throws -> Self {
        let base = directory.appending(path: role)
        guard ["model.mlmodelc", "model.mlpackage"].contains(where: { FileManager.default.fileExists(atPath: base.appending(path: $0).path) }) else {
            throw InferenceError(code: "model_missing", message: "Instale models/\(role)/model.mlpackage, metadata.json e labels.json.", status: 503)
        }
        func data(_ name: String, limit: Int) throws -> Data {
            let url = base.appending(path: name)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit else {
                throw InferenceError(code: "invalid_model_metadata", message: "Arquivo ausente ou excede limite: \(role)/\(name).")
            }
            return try Data(contentsOf: url)
        }
        let value = try JSONDecoder().decode(Self.self, from: data("metadata.json", limit: 1_048_576))
        try value.validate(role: role)
        let labels = try JSONDecoder().decode([String].self, from: data("labels.json", limit: 65_536))
        guard labels == value.classNames else { throw InferenceError(code: "invalid_model_metadata", message: "labels.json difere de class_names: \(role).") }
        return value
    }
}

struct YOLOModelStatus: Codable, Sendable {
    let role: String
    let installed: Bool
    let status: String
    var coremlVerified: Bool? = nil
    var simulationPassed: Bool? = nil
    var classNames: [String] = []
}

struct DetectionBox: Codable, Sendable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    var area: Double { max(0, width) * max(0, height) }
    func iou(_ other: Self) -> Double {
        let intersection = max(0, min(x + width, other.x + other.width) - max(x, other.x)) *
            max(0, min(y + height, other.y + other.height) - max(y, other.y))
        return intersection / max(area + other.area - intersection, 1e-12)
    }
}
struct ObjectDetection: Codable, Sendable {
    let label: String
    let classID: Int
    let confidence: Float
    let bboxNorm: DetectionBox
    let bboxPx: DetectionBox
    enum CodingKeys: String, CodingKey { case label, confidence, classID = "class_id", bboxNorm = "bbox_norm", bboxPx = "bbox_px" }
}

/// Coordinates refer to the EXIF-oriented image, not its unrotated encoded raster.
struct LetterboxGeometry: Codable, Sendable {
    let width: Int
    let height: Int
    let scale: Double
    let resizedWidth: Int
    let resizedHeight: Int
    let left: Int
    let top: Int
    init(width: Int, height: Int) {
        self.width = width; self.height = height
        scale = min(640 / Double(width), 640 / Double(height))
        resizedWidth = max(1, min(640, Int((Double(width) * scale).rounded(.toNearestOrEven))))
        resizedHeight = max(1, min(640, Int((Double(height) * scale).rounded(.toNearestOrEven))))
        left = (640 - resizedWidth) / 2; top = (640 - resizedHeight) / 2
    }
    func original(_ box: DetectionBox) -> DetectionBox {
        let x = min(Double(width), max(0, (box.x - Double(left)) / scale))
        let y = min(Double(height), max(0, (box.y - Double(top)) / scale))
        let right = min(Double(width), max(0, (box.x + box.width - Double(left)) / scale))
        let bottom = min(Double(height), max(0, (box.y + box.height - Double(top)) / scale))
        return DetectionBox(x: x, y: y, width: max(0, right - x), height: max(0, bottom - y))
    }
}

enum YOLOPreprocessor {
    /// Half-pixel bilinear sampling, RGB/NCHW and padding 114. Byte rounding may
    /// differ from OpenCV's fixed point kernels; production image parity is pending.
    static func tensor(_ image: RGBImage, check: () throws -> Void = {}) throws -> ([Float], LetterboxGeometry) {
        let geometry = LetterboxGeometry(width: image.width, height: image.height)
        var output = [Float](repeating: 114 / 255, count: 3 * 640 * 640)
        for y in 0..<geometry.resizedHeight {
            if y % 16 == 0 { try check() }
            let sy = max(0, (Double(y) + 0.5) * Double(image.height) / Double(geometry.resizedHeight) - 0.5)
            let y0 = min(image.height - 1, Int(sy)), y1 = min(image.height - 1, y0 + 1), fy = sy - Double(y0)
            for x in 0..<geometry.resizedWidth {
                let sx = max(0, (Double(x) + 0.5) * Double(image.width) / Double(geometry.resizedWidth) - 0.5)
                let x0 = min(image.width - 1, Int(sx)), x1 = min(image.width - 1, x0 + 1), fx = sx - Double(x0)
                for c in 0..<3 {
                    let a = Double(image.pixels[(y0 * image.width + x0) * 3 + c])
                    let b = Double(image.pixels[(y0 * image.width + x1) * 3 + c])
                    let d = Double(image.pixels[(y1 * image.width + x0) * 3 + c])
                    let e = Double(image.pixels[(y1 * image.width + x1) * 3 + c])
                    let value = ((a * (1 - fx) + b * fx) * (1 - fy) + (d * (1 - fx) + e * fx) * fy).rounded()
                    output[c * 640 * 640 + (y + geometry.top) * 640 + x + geometry.left] = Float(value) / 255
                }
            }
        }
        return (output, geometry)
    }
}

enum YOLOPostprocessor {
    static func detections(shape: [Int], labels: [String], geometry: LetterboxGeometry, options: DetectionOptions,
                           value: (Int, Int) -> Float, check: () throws -> Void = {}) throws -> [ObjectDetection] {
        try options.validate()
        guard shape == [1, labels.count + 4, 8400], !labels.isEmpty else {
            throw InferenceError(code: "invalid_detection_output", message: "YOLO requer [1,4+C,8400].")
        }
        struct Candidate { let anchor: Int; let classID: Int; let score: Float; let box: DetectionBox }
        var candidates: [Candidate] = []
        for anchor in 0..<8400 {
            if anchor % 128 == 0 { try check() }
            let box = (0..<4).map { value($0, anchor) }
            var best: Float = -1, classID = 0
            for c in labels.indices {
                let score = value(4 + c, anchor)
                guard score.isFinite, (0...1).contains(score) else {
                    throw InferenceError(code: "invalid_detection_output", message: "Score YOLO não finito ou fora de [0,1].")
                }
                if score > best { best = score; classID = c }
            }
            guard box.allSatisfy(\.isFinite), box[2] >= 0, box[3] >= 0 else {
                throw InferenceError(code: "invalid_detection_output", message: "Caixa YOLO inválida.")
            }
            guard Double(best) > options.confidence, box[2] > 0, box[3] > 0 else { continue }
            candidates.append(Candidate(anchor: anchor, classID: classID, score: best,
                box: DetectionBox(x: Double(box[0]) - Double(box[2]) / 2, y: Double(box[1]) - Double(box[3]) / 2,
                                  width: Double(box[2]), height: Double(box[3]))))
        }
        candidates.sort { $0.score == $1.score ? $0.anchor < $1.anchor : $0.score > $1.score }
        var kept: [Candidate] = []
        for candidate in candidates {
            try check()
            if kept.contains(where: { (options.classAgnostic || $0.classID == candidate.classID) && $0.box.iou(candidate.box) > options.iou }) { continue }
            kept.append(candidate)
            if kept.count == 300 { break }
        }
        try check()
        return kept.compactMap { candidate in
            let pixels = geometry.original(candidate.box)
            guard pixels.area > 0 else { return nil }
            return ObjectDetection(label: labels[candidate.classID], classID: candidate.classID, confidence: candidate.score,
                bboxNorm: DetectionBox(x: pixels.x / Double(geometry.width), y: pixels.y / Double(geometry.height),
                    width: pixels.width / Double(geometry.width), height: pixels.height / Double(geometry.height)), bboxPx: pixels)
        }
    }
    static func detections(_ array: MLMultiArray, labels: [String], geometry: LetterboxGeometry,
                           options: DetectionOptions, check: () throws -> Void) throws -> [ObjectDetection] {
        guard array.dataType == .float32, array.shape.map(\.intValue) == [1, labels.count + 4, 8400],
              array.strides.count == 3, array.strides.allSatisfy({ $0.intValue > 0 }) else {
            throw InferenceError(code: "invalid_detection_output", message: "Tipo/shape/strides da saída YOLO incompatíveis.")
        }
        let pointer = array.dataPointer.assumingMemoryBound(to: Float.self)
        let channel = array.strides[1].intValue, anchor = array.strides[2].intValue
        return try detections(shape: array.shape.map(\.intValue), labels: labels, geometry: geometry, options: options,
                              value: { pointer[$0 * channel + $1 * anchor] }, check: check)
    }
}
