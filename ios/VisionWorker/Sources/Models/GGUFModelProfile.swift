import Foundation
import CryptoKit

/// A declarative image-embedding contract for architectures supported by the
/// bundled llama.cpp/mtmd revision. Model identities and weights are never built in.
struct GGUFModelProfile: Codable, Equatable, Sendable {
    struct Artifact: Codable, Equatable, Sendable {
        let name: String
        let purpose: String
        let bytes: Int
        let sha256: String
    }
    struct Preprocessing: Codable, Equatable, Sendable {
        let recipe: String
        let patchMultiple: Int
        let minimumTokens: Int
        let maximumTokens: Int
        let exifTranspose: Bool
        enum CodingKeys: String, CodingKey {
            case recipe, patchMultiple = "patch_multiple", minimumTokens = "minimum_tokens"
            case maximumTokens = "maximum_tokens", exifTranspose = "exif_transpose"
        }
    }
    static let backendRevision = "88aaf325a7026ac1127d0897394b0a3d6413dc2a"
    let schema: Int
    let backend: String
    let kind: String
    let role: String
    let modelID: String
    let revision: String
    let runtimeRevision: String
    let dimension: Int
    let files: [Artifact]
    let prompt: String
    let addSpecial: Bool
    let parseSpecial: Bool
    let pooling: String
    let compute: String
    let contextTokens: Int
    let batchTokens: Int
    let threads: Int
    let loadAllowanceBytes: UInt64
    let preprocessing: Preprocessing
    enum CodingKeys: String, CodingKey {
        case schema, backend, kind, role, revision, dimension, files, prompt, pooling, compute, threads, preprocessing
        case modelID = "model_id", runtimeRevision = "runtime_revision", addSpecial = "add_special"
        case parseSpecial = "parse_special", contextTokens = "context_tokens", batchTokens = "batch_tokens"
        case loadAllowanceBytes = "load_allowance_bytes"
    }
    var digest: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: (try? encoder.encode(self)) ?? Data()).map { String(format: "%02x", $0) }.joined()
    }
    var selectionKind: String { "gguf_embedding:" + digest }
    func validate(role expected: String) throws {
        let reserved = ["siglip", "dino", "ccip", "danbooru", "tagger", "tags", "rating", "thumbnail", "yolo", "yolo11"] + YOLOMetadata.roles
        guard schema == 1, backend == "llama.cpp", kind == "gguf_embedding", role == expected,
              DynamicModelRegistry.validRole(role), !reserved.contains(role),
              !modelID.isEmpty, modelID.utf8.count <= 256, !revision.isEmpty, revision.utf8.count <= 128,
              runtimeRevision == Self.backendRevision, (1...8192).contains(dimension),
              files.count == 2, Set(files.map(\.purpose)) == Set(["language", "vision"]), Set(files.map(\.name)).count == 2,
              files.allSatisfy({ $0.name.hasSuffix(".gguf") && !$0.name.contains("/") && !$0.name.contains("\\") &&
                  !$0.name.hasPrefix(".") && $0.name.utf8.count <= 128 && (1...4_000_000_000).contains($0.bytes) &&
                  $0.sha256.count == 64 && $0.sha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) }),
              prompt.components(separatedBy: "{media}").count == 2, prompt.utf8.count <= 4096, !prompt.utf8.contains(0),
              ["last", "mean", "cls"].contains(pooling), ["cpu_only", "metal"].contains(compute),
              (512...32768).contains(contextTokens), (32...2048).contains(batchTokens), batchTokens <= contextTokens,
              (1...8).contains(threads), (256_000_000...3_500_000_000).contains(loadAllowanceBytes),
              preprocessing.recipe == "rgb_bicubic_patch_v1", (1...64).contains(preprocessing.patchMultiple),
              (1...8192).contains(preprocessing.minimumTokens),
              (preprocessing.minimumTokens...8192).contains(preprocessing.maximumTokens),
              preprocessing.maximumTokens + 128 <= contextTokens else {
            throw InferenceError(code: "invalid_gguf_profile", message: "Manifesto GGUF incompatível com o backend instalado: \(expected).")
        }
    }
    static func read(directory: URL, role: String) throws -> Self {
        let file = directory.appending(path: role).appending(path: "profile.json")
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 65536,
              let data = try? Data(contentsOf: file), let profile = try? JSONDecoder().decode(Self.self, from: data) else {
            throw InferenceError(code: "invalid_gguf_profile", message: "Instale models/\(role)/profile.json válido (até 64 KiB).", status: 503)
        }
        try profile.validate(role: role)
        return profile
    }
    static func catalog(directory: URL) -> [Self] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(128).compactMap {
            try? read(directory: directory, role: $0.lastPathComponent)
        }
    }
    func validateFiles(_ directory: URL, hashes: Bool, check: () throws -> Void) throws {
        for artifact in files {
            try check()
            let url = directory.appending(path: artifact.name)
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true, values.fileSize == artifact.bytes else {
                throw InferenceError(code: "model_missing", message: "Arquivo GGUF ausente/incompleto: \(role)/\(artifact.name).", status: 503)
            }
            if hashes {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                var hash = SHA256()
                while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
                    try check()
                    hash.update(data: chunk)
                }
                guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == artifact.sha256 else {
                    throw InferenceError(code: "invalid_model_hash", message: "SHA-256 GGUF incompatível: \(artifact.name).")
                }
            }
        }
    }
    func dimensions(width: Int, height: Int) throws -> (Int, Int) {
        guard width > 0, height > 0, max(Double(width) / Double(height), Double(height) / Double(width)) <= 200 else {
            throw InferenceError(code: "invalid_image_aspect", message: "Proporção de imagem excede 200:1.")
        }
        let factor = Double(preprocessing.patchMultiple), w = Double(width), h = Double(height)
        let minimum = Double(preprocessing.minimumTokens) * factor * factor
        let maximum = Double(preprocessing.maximumTokens) * factor * factor
        var tw = max(factor, (w / factor).rounded(.toNearestOrEven) * factor)
        var th = max(factor, (h / factor).rounded(.toNearestOrEven) * factor)
        if tw * th > maximum {
            let scale = sqrt(w * h / maximum)
            tw = max(factor, floor(w / scale / factor) * factor)
            th = max(factor, floor(h / scale / factor) * factor)
        } else if tw * th < minimum {
            let scale = sqrt(minimum / (w * h))
            tw = ceil(w * scale / factor) * factor
            th = ceil(h * scale / factor) * factor
        }
        return (Int(tw), Int(th))
    }
    func prepare(_ data: Data, metadata: ImageMetadata, shared: RequestImage) throws -> RGBImage {
        var decodeMetadata = metadata
        if !preprocessing.exifTranspose { decodeMetadata.orientation = 1 }
        let image = try ImagePreprocessor.decode(data, metadata: decodeMetadata, draftSize: nil, shared: shared)
        let (w, h) = try dimensions(width: image.width, height: image.height)
        return ImagePreprocessor.resize(image, width: w, height: h, bicubic: true)
    }
    func normalize(_ values: [Float]) throws -> [Float] {
        guard values.count == dimension, values.allSatisfy(\.isFinite) else {
            throw InferenceError(code: "invalid_embedding", message: "Embedding incompatível com a dimensão do manifesto.")
        }
        let norm = sqrt(values.reduce(0.0) { $0 + Double($1) * Double($1) })
        guard norm.isFinite, norm > 0 else { throw InferenceError(code: "invalid_embedding", message: "Embedding nulo.") }
        return values.map { Float(Double($0) / norm) }
    }
}
