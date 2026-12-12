import Foundation
import CryptoKit
import CoreML
import Darwin
import ZIPFoundation

struct DynamicModelMetadata: Codable, Sendable, Equatable {
    let role: String
    let kind: String
    let weightClass: String
    let classNames: [String]?
    let sha256: String
    let compiledAt: String
    enum CodingKeys: String, CodingKey {
        case role, kind, sha256
        case weightClass = "weight_class", classNames = "class_names", compiledAt = "compiled_at"
    }
    init(role: String, kind: String, weightClass: String, classNames: [String]? = nil, sha256: String, compiledAt: String = "") {
        self.role = role; self.kind = kind; self.weightClass = weightClass
        self.classNames = classNames; self.sha256 = sha256; self.compiledAt = compiledAt
    }
    // compiled_at is produced by the device, not trusted from the upload.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decode(String.self, forKey: .role)
        kind = try c.decode(String.self, forKey: .kind)
        weightClass = try c.decode(String.self, forKey: .weightClass)
        classNames = try c.decodeIfPresent([String].self, forKey: .classNames)
        sha256 = try c.decode(String.self, forKey: .sha256)
        compiledAt = try c.decodeIfPresent(String.self, forKey: .compiledAt) ?? ""
    }
}

struct DynamicModelSummary: Codable, Sendable {
    let role: String
    let kind: String
    let weightClass: String
    let sha256: String?
    let source: String
    let loadedInCache: Bool
    let hasRollback: Bool
    var backend: String? = nil
    var modelID: String? = nil
    var dimension: Int? = nil
    var revision: String? = nil
    enum CodingKeys: String, CodingKey {
        case role, kind, sha256, source
        case weightClass = "weight_class", loadedInCache = "loaded_in_cache", hasRollback = "has_rollback"
        case backend, modelID = "model_id", dimension, revision
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role); try container.encode(kind, forKey: .kind)
        try container.encode(weightClass, forKey: .weightClass)
        if let sha256 { try container.encode(sha256, forKey: .sha256) }
        else { try container.encodeNil(forKey: .sha256) }
        try container.encode(source, forKey: .source); try container.encode(loadedInCache, forKey: .loadedInCache)
        try container.encode(hasRollback, forKey: .hasRollback)
        try container.encodeIfPresent(backend, forKey: .backend)
        try container.encodeIfPresent(modelID, forKey: .modelID)
        try container.encodeIfPresent(dimension, forKey: .dimension)
        try container.encodeIfPresent(revision, forKey: .revision)
    }
}

struct RegisteredDynamicModel: Sendable {
    let metadata: DynamicModelMetadata
    let compiledURL: URL
    let auxiliaryURL: URL
}

enum DynamicModelRegistryError: Error {
    case invalidRole, invalidMetadata, hashMismatch, invalidArchive, notFound, busy
}

/// The role symlink points to an immutable generation. A rename publishes the
/// compiled model and metadata together; all updates are serialized by the actor.
actor DynamicModelRegistry {
    static let shared = DynamicModelRegistry()
    typealias Extractor = @Sendable (URL, URL) throws -> URL
    typealias Compiler = @Sendable (URL) throws -> URL
    typealias ContractValidator = @Sendable (DynamicModelMetadata, URL) throws -> Void
    nonisolated let baseURL: URL
    private nonisolated let publicationLock = NSLock()
    private let extract: Extractor
    private let compile: Compiler
    private let validateContract: ContractValidator
    private let files = FileManager.default
    private var installing = false

    init(baseURL: URL = URL.applicationSupportDirectory.appending(path: "models"),
         extract: @escaping Extractor = DynamicModelRegistry.extractArchive,
         compile: @escaping Compiler = { try MLModel.compileModel(at: $0) },
         validateContract: @escaping ContractValidator = DynamicModelRegistry.validateContract) {
        self.baseURL = baseURL; self.extract = extract; self.compile = compile; self.validateContract = validateContract
    }

    static func validRole(_ role: String) -> Bool {
        (1...64).contains(role.utf8.count) && role.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func install(role: String, metadata: DynamicModelMetadata, zipData: Data) async throws -> DynamicModelSummary {
        guard Self.validRole(role), role == metadata.role else { throw DynamicModelRegistryError.invalidRole }
        guard ["yolo", "embedding"].contains(metadata.kind), ["light", "heavy"].contains(metadata.weightClass),
              metadata.classNames?.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) ?? true else { throw DynamicModelRegistryError.invalidMetadata }
        guard !zipData.isEmpty, metadata.sha256 == Self.hash(zipData) else { throw DynamicModelRegistryError.hashMismatch }
        guard !installing else { throw DynamicModelRegistryError.busy }
        installing = true
        defer { installing = false }
        let temp = FileManager.default.temporaryDirectory.appending(path: "vision-model-\(UUID().uuidString)")
        try files.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temp) }
        let extract = self.extract, compile = self.compile, validateContract = self.validateContract
        let compiled = try await Task.detached(priority: .utility) {
            let archive = temp.appending(path: "upload.zip")
            try zipData.write(to: archive, options: .atomic)
            let unpacked = temp.appending(path: "unpacked")
            try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
            let package = try extract(archive, unpacked)
            guard package.standardizedFileURL.path.hasPrefix(unpacked.standardizedFileURL.path + "/"), package.pathExtension == "mlpackage" else {
                throw DynamicModelRegistryError.invalidArchive
            }
            try validateContract(metadata, unpacked)
            let result = try compile(package)
            return (result, unpacked)
        }.value
        defer { if !compiled.0.standardizedFileURL.path.hasPrefix(temp.standardizedFileURL.path + "/") { try? files.removeItem(at: compiled.0) } }
        try Task.checkCancellation()
        let final = DynamicModelMetadata(role: role, kind: metadata.kind, weightClass: metadata.weightClass,
                                         classNames: metadata.classNames, sha256: metadata.sha256,
                                         compiledAt: ISO8601DateFormatter().string(from: Date()))
        let old = try read(role: role, label: "current")
        try await Task.detached(priority: .utility) { [self] in
            try publish(role: role, current: (final, compiled.0, compiled.1), previous: old)
        }.value
        return summary(final, rollback: old != nil)
    }

    func rollback(role: String) async throws -> DynamicModelSummary {
        guard Self.validRole(role) else { throw DynamicModelRegistryError.invalidRole }
        guard !installing else { throw DynamicModelRegistryError.busy }
        installing = true
        defer { installing = false }
        guard let previous = try read(role: role, label: "previous") else { throw DynamicModelRegistryError.notFound }
        let current = try read(role: role, label: "current")
        try await Task.detached(priority: .utility) { [self] in
            try publish(role: role, current: previous, previous: current)
        }.value
        return summary(previous.0, rollback: current != nil)
    }
    func remove(role: String) throws {
        guard Self.validRole(role) else { throw DynamicModelRegistryError.invalidRole }
        guard !installing else { throw DynamicModelRegistryError.busy }
        let link = baseURL.appending(path: role)
        guard files.fileExists(atPath: link.path) else { throw DynamicModelRegistryError.notFound }
        let old = try publicationLock.withLock {
            let target = try? files.destinationOfSymbolicLink(atPath: link.path)
            try files.removeItem(at: link)
            return target
        }
        cleanup(old)
    }
    nonisolated func resolve(role: String) -> RegisteredDynamicModel? {
        guard Self.validRole(role) else { return nil }
        return publicationLock.withLock {
            let base = baseURL.appending(path: role).resolvingSymlinksInPath()
            let model = base.appending(path: "current.mlmodelc")
            guard let data = try? Data(contentsOf: base.appending(path: "current.meta.json")),
                  let meta = try? JSONDecoder().decode(DynamicModelMetadata.self, from: data), meta.role == role,
                  FileManager.default.fileExists(atPath: model.path) else { return nil }
            return RegisteredDynamicModel(metadata: meta, compiledURL: model, auxiliaryURL: base.appending(path: "current.aux"))
        }
    }
    func list() -> [DynamicModelSummary] {
        let entries = (try? files.contentsOfDirectory(atPath: baseURL.path)) ?? []
        return entries.sorted().compactMap { role in
            guard Self.validRole(role), let model = try? read(role: role, label: "current") else { return nil }
            return summary(model.0, rollback: (try? read(role: role, label: "previous")) != nil)
        }
    }
    private func summary(_ meta: DynamicModelMetadata, rollback: Bool) -> DynamicModelSummary {
        DynamicModelSummary(role: meta.role, kind: meta.kind, weightClass: meta.weightClass, sha256: meta.sha256,
                            source: "dynamic", loadedInCache: false, hasRollback: rollback)
    }
    private typealias Pair = (DynamicModelMetadata, URL, URL)
    private func read(role: String, label: String) throws -> Pair? {
        try publicationLock.withLock {
            let base = baseURL.appending(path: role)
            let file = base.appending(path: "\(label).meta.json")
            guard files.fileExists(atPath: file.path) else { return nil }
            let meta = try JSONDecoder().decode(DynamicModelMetadata.self, from: Data(contentsOf: file))
            let model = base.appending(path: "\(label).mlmodelc")
            guard meta.role == role, files.fileExists(atPath: model.path) else { throw DynamicModelRegistryError.invalidMetadata }
            return (meta, model, base.appending(path: "\(label).aux"))
        }
    }
    private nonisolated func publish(role: String, current: Pair, previous: Pair?) throws {
        let files = FileManager.default
        let versions = baseURL.appending(path: ".versions")
        try files.createDirectory(at: versions, withIntermediateDirectories: true)
        let name = UUID().uuidString, generation = versions.appending(path: UUID().uuidString)
        try files.createDirectory(at: generation, withIntermediateDirectories: false)
        let tempLink = baseURL.appending(path: ".link-\(name)")
        var committed = false
        defer { try? files.removeItem(at: tempLink); if !committed { try? files.removeItem(at: generation) } }
        func write(_ pair: Pair, _ label: String) throws {
            try files.copyItem(at: pair.1, to: generation.appending(path: "\(label).mlmodelc"))
            try JSONEncoder().encode(pair.0).write(to: generation.appending(path: "\(label).meta.json"), options: .atomic)
            let aux = generation.appending(path: "\(label).aux")
            try files.createDirectory(at: aux, withIntermediateDirectories: false)
            // Only the small, known contract files are persisted, never the package.
            for file in ["manifest.json", "metadata.json", "labels.json"] {
                let source = pair.2.appending(path: file)
                if files.fileExists(atPath: source.path) { try files.copyItem(at: source, to: aux.appending(path: file)) }
            }
        }
        try write(current, "current")
        if let previous { try write(previous, "previous") }
        let link = baseURL.appending(path: role)
        try files.createSymbolicLink(atPath: tempLink.path, withDestinationPath: ".versions/\(generation.lastPathComponent)")
        let old = try publicationLock.withLock {
            let target = try? files.destinationOfSymbolicLink(atPath: link.path)
            guard rename(tempLink.path, link.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return target
        }
        committed = true; cleanup(old)
    }
    private nonisolated func cleanup(_ target: String?) {
        let files = FileManager.default
        guard let target, target.hasPrefix(".versions/"), UUID(uuidString: String(target.dropFirst(10))) != nil else { return }
        try? files.removeItem(at: baseURL.appending(path: target))
    }

    static func extractArchive(_ archiveURL: URL, _ destination: URL) throws -> URL {
        let archive: Archive
        do { archive = try Archive(url: archiveURL, accessMode: .read) }
        catch { throw DynamicModelRegistryError.invalidArchive }
        var names = Set<String>(), packages = Set<String>(), total: UInt64 = 0
        let entries = Array(archive)
        guard !entries.isEmpty, entries.count <= 100_000 else { throw DynamicModelRegistryError.invalidArchive }
        for entry in entries {
            let raw = entry.path
            let components = raw.split(separator: "/", omittingEmptySubsequences: false)
            let parts = raw.hasSuffix("/") ? components.dropLast() : components[...]
            guard !raw.hasPrefix("/"), !raw.contains("\\"), !raw.contains("\0"), !parts.isEmpty,
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }), entry.type != .symlink,
                  names.insert(parts.joined(separator: "/")).inserted else { throw DynamicModelRegistryError.invalidArchive }
            guard entry.uncompressedSize <= 1_073_741_824 - total else { throw DynamicModelRegistryError.invalidArchive }
            total += entry.uncompressedSize
            for (index, component) in parts.enumerated() where component.hasSuffix(".mlpackage") {
                packages.insert(parts.prefix(index + 1).joined(separator: "/"))
            }
        }
        guard packages.count == 1, let package = packages.first else { throw DynamicModelRegistryError.invalidArchive }
        do {
            for entry in entries {
                let target = destination.appending(path: entry.path)
                let crc = try archive.extract(entry, to: target)
                guard entry.type == .directory || crc == entry.checksum else { throw DynamicModelRegistryError.invalidArchive }
            }
        } catch { throw DynamicModelRegistryError.invalidArchive }
        return destination.appending(path: package)
    }

    static func validateContract(_ metadata: DynamicModelMetadata, _ directory: URL) throws {
        func data(_ name: String, limit: Int) throws -> Data {
            let url = directory.appending(path: name)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit,
                  let bytes = try? Data(contentsOf: url) else { throw DynamicModelRegistryError.invalidMetadata }
            return bytes
        }
        do {
            if metadata.kind == "yolo" {
                guard !["siglip", "dino", "ccip", "danbooru", "tags", "rating", "tagger", "thumbnail", "yolo", "yolo11"].contains(metadata.role) else {
                    throw DynamicModelRegistryError.invalidMetadata
                }
                let detection = try JSONDecoder().decode(YOLOMetadata.self, from: data("metadata.json", limit: 1_048_576))
                let labels = try JSONDecoder().decode([String].self, from: data("labels.json", limit: 65_536))
                try detection.validate(role: metadata.role)
                guard labels == detection.classNames, metadata.classNames == nil || metadata.classNames == labels else {
                    throw DynamicModelRegistryError.invalidMetadata
                }
            } else {
                let manifest = try JSONDecoder().decode(ModelManifest.self, from: data("manifest.json", limit: 8 * 1_024 * 1_024))
                try manifest.validate(role: metadata.role)
            }
        } catch { throw DynamicModelRegistryError.invalidMetadata }
    }
}
