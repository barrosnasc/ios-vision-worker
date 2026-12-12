import Foundation

/// The Elixir client sends comma-separated query parameters with a raw image body.
/// Explicit steps restrict models (models=tagger&steps=rating must not emit tags).
struct PipelineSelection: Codable, Equatable, Sendable {
    let models: [String]
    let steps: [String]
    var backendProfiles: [String: String] = [:]
    var usesGGUF: Bool { !backendProfiles.isEmpty }
    var thumbnailOptions = ThumbnailOptions()
    var detectionOptions = DetectionOptions()
    var cascadeRole: String? = nil
    var rawRGB = false
    var preletterboxed = false
    var wasmSteps: [String] = []
    var streamPipelineOnly = false
    var includesThumbnail: Bool { steps.contains("thumbnail") }
    var modelSelection: Self { Self(models: models, steps: steps.filter { $0 != "thumbnail" && !wasmSteps.contains($0) }, backendProfiles: backendProfiles, detectionOptions: detectionOptions, cascadeRole: cascadeRole, rawRGB: rawRGB, preletterboxed: preletterboxed) }
    static let metadata = PipelineSelection(models: [], steps: [])
    var isEmpty: Bool { steps.isEmpty }
    var profile: String {
        let base = steps.sorted().joined(separator: "+") + backendProfiles.sorted { $0.key < $1.key }.map { ":" + $0.key + ":" + $0.value }.joined()
        guard models.contains(where: { !["siglip", "dino", "ccip", "danbooru"].contains($0) && backendProfiles[$0] == nil }) else { return base }
        return base + (cascadeRole.map { ":cascade:" + $0 } ?? "") + ":\(detectionOptions.compute.rawValue):\(detectionOptions.confidence):\(detectionOptions.iou):\(detectionOptions.classAgnostic):\(detectionOptions.fallbackCPU)"
    }

    static func parse(models: String?, steps: String?, dynamicSteps: Set<String> = [], dynamicModels: [String: String] = [:]) throws -> Self {
        func tokens(_ value: String?) -> [String] {
            (value ?? "").split(separator: ",").map {
                let value = $0.trimmingCharacters(in: .whitespaces)
                return dynamicSteps.contains(value) ? value : value.lowercased()
            }
        }
        func expand(_ token: String) throws -> [String] {
            switch token {
            case "siglip", "dino", "ccip", "rating", "thumbnail": return [token]
            case "yolo11n", "vehicle_full", "plate_full3": return [token]
            case "yolo", "yolo11": return ["yolo11n"]
            case "tags", "tagging": return ["tags"]
            case "tagger", "danbooru": return ["tags", "rating"]
            default:
                if dynamicModels[token] == "yolo" || dynamicModels[token]?.hasPrefix("gguf_embedding:") == true { return [token] }
                if dynamicSteps.contains(token) { return [token] }
                throw InferenceError(code: "unsupported_step", message: "Step não suportado: \(token).", status: 400)
            }
        }
        let modelTokens = tokens(models), stepTokens = tokens(steps)
        let allowed = try modelTokens.flatMap(expand)
        let detectors = allowed.filter { YOLOMetadata.roles.contains($0) || dynamicModels[$0] == "yolo" }
        let requested = try stepTokens.flatMap { token in
            if ["yolo", "yolo11"].contains(token), detectors.count == 1 { return detectors }
            return try expand(token)
        }
        let selected = stepTokens.isEmpty ? allowed : requested
        func role(_ step: String) -> String { ["tags", "rating"].contains(step) ? "danbooru" : step }
        if !modelTokens.isEmpty && requested.contains(where: { $0 != "thumbnail" && !dynamicSteps.contains($0) && !allowed.map(role).contains(role($0)) }) {
            throw InferenceError(code: "inconsistent_selection", message: "steps requer um modelo ausente em models.", status: 400)
        }
        let native = ["siglip", "dino", "ccip", "tags", "rating", "yolo11n", "vehicle_full", "plate_full3", "thumbnail"] + dynamicModels.filter { $0.value == "yolo" && !YOLOMetadata.roles.contains($0.key) }.keys.sorted() + dynamicModels.filter { $0.value.hasPrefix("gguf_embedding:") }.keys.sorted()
        let dynamic = selected.filter { dynamicSteps.contains($0) && !native.contains($0) }
        let ordered = native.filter { selected.contains($0) } + dynamic.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        if (models != nil || steps != nil) && ordered.isEmpty {
            throw InferenceError(code: "empty_selection", message: "Informe ao menos um modelo/step.", status: 400)
        }
        var roles: [String] = []
        for step in ordered where step != "thumbnail" && !dynamic.contains(step) && !roles.contains(role(step)) { roles.append(role(step)) }
        guard roles.filter({ YOLOMetadata.roles.contains($0) || dynamicModels[$0] == "yolo" }).count <= 1 else {
            throw InferenceError(code: "inconsistent_selection", message: "Selecione um único role YOLO por job.", status: 400)
        }
        return Self(models: roles, steps: ordered, backendProfiles: dynamicModels.filter { roles.contains($0.key) && $0.value.hasPrefix("gguf_embedding:") }, wasmSteps: Array(ordered.filter { dynamic.contains($0) }))
    }
}

struct InferenceError: Error, Sendable {
    let code: String
    let message: String
    var status: Int = 422
}

struct EmbeddingResult: Codable, Sendable {
    let model: String
    let vector: [Float]
}
struct ImageTag: Codable, Sendable {
    let name: String
    let confidence: Float
    let kind: String
    let source: String
}
struct ImageRating: Codable, Sendable {
    let name: String
    let score: Float
}
struct InferenceExecutionFailure: Error {
    let cause: any Error
    let executedModels: [String]
    var summary: InferenceSummary? = nil
}

struct InferenceResult: Sendable {
    var embeddings: [String: EmbeddingResult] = [:]
    var tags: [ImageTag]? = nil
    var ratings: [ImageRating]? = nil
    var executedModels: [String] = []
    var decodeMS: Double = 0
    var loadMS: Double = 0
    var inferMS: Double = 0
    var cacheEvents: [SlotAccess] = []
    var detections: [ObjectDetection]? = nil
    var modelRole: String? = nil
    var coremlVerified: Bool? = nil
    var modelStatus: String? = nil
    var detectionGeometry: LetterboxGeometry? = nil
    var cascadeDetections: [CascadeDetection]? = nil
    var postprocessMS: Double = 0
    var summary: InferenceSummary {
        InferenceSummary(decodeMS: decodeMS, loadMS: loadMS, inferMS: inferMS, cacheEvents: cacheEvents)
    }
}

struct ModelManifest: Codable, Sendable {
    struct Label: Codable, Sendable { let name: String; let category: Int }
    let schema: Int
    let role: String
    let modelID: String
    let input: String
    let output: String
    let size: Int
    let labels: [Label]?
    // Generated only after real ONNX Runtime / Core ML predictions pass parity.
    let parityCosine: Double?

    var detection: YOLOMetadata? = nil

    static let identifiers = ["siglip": "siglip-base-patch16-224", "dino": "dinov2-base", "ccip": "ccip-caformer_b36-24", "danbooru": "wd14-danbooru"]
    func validate(role expected: String) throws {
        guard schema == 1, role == expected, modelID == Self.identifiers[expected],
              size == ["siglip": 224, "dino": 672, "ccip": 384, "danbooru": 448][expected],
              !input.isEmpty, !output.isEmpty,
              let cosine = parityCosine, cosine.isFinite, cosine >= 0.999, cosine <= 1.000001,
              role != "danbooru" || (!(labels?.isEmpty ?? true) && labels!.count <= 100_000 &&
                Set(labels!.filter { $0.category == 9 }.map(\.name)) == Set(["general", "sensitive", "questionable", "explicit"])) else {
            throw InferenceError(code: "invalid_model_manifest", message: "Manifest inválido ou modelo sem paridade >=0.999: \(expected).")
        }
    }
}

enum InferencePostprocessing {
    static func embedding(_ values: [Float]) throws -> [Float] {
        guard values.count == 768, values.allSatisfy(\.isFinite) else {
            throw InferenceError(code: "invalid_embedding", message: "O modelo deve retornar 768 valores finitos.")
        }
        let norm = sqrt(values.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0 else { throw InferenceError(code: "invalid_embedding", message: "Embedding nulo ou não finito.") }
        return values.map { $0 / norm }
    }
    static func tagging(_ scores: [Float], labels: [ModelManifest.Label]) throws -> ([ImageTag], [ImageRating]) {
        guard scores.count == labels.count, scores.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw InferenceError(code: "invalid_tag_scores", message: "Scores Danbooru incompatíveis com labels/probabilidades.")
        }
        var tags: [(Int, ImageTag)] = [], ratings: [(Int, ImageRating)] = []
        for (index, pair) in zip(labels, scores).enumerated() {
            let (label, score) = pair
            if label.category == 9 { ratings.append((index, ImageRating(name: label.name, score: score))); continue }
            guard score >= (label.category == 4 ? 0.85 : 0.35) else { continue }
            tags.append((index, ImageTag(name: label.name, confidence: score,
                kind: [1: "artist", 3: "copyright", 4: "character", 5: "meta"][label.category] ?? "general", source: "danbooru")))
        }
        return (tags.sorted { $0.1.confidence == $1.1.confidence ? $0.0 < $1.0 : $0.1.confidence > $1.1.confidence }.prefix(35).map(\.1),
                ratings.sorted { $0.1.score == $1.1.score ? $0.0 < $1.0 : $0.1.score > $1.1.score }.map(\.1))
    }
}

struct CascadeDetection: Codable, Sendable {
    let parentIndex: Int
    let detections: [ObjectDetection]
}
