import Foundation
import CryptoKit
import Darwin
@_spi(Fuzzing) import WasmKit

enum WasmModuleKind: String, Codable, Sendable { case ui, analyzer, pipeline }

struct WasmModuleManifest: Codable, Sendable, Equatable {
    let id: String
    let kind: WasmModuleKind
    let abiVersion: Int
    let version: String
    let sha256: String
    let entryStep: String?
    let requires: [String]

    enum CodingKeys: String, CodingKey {
        case id, kind, version, sha256, requires
        case abiVersion = "abi_version", entryStep = "entry_step"
    }
}

struct WasmModuleSummary: Codable, Sendable, Equatable {
    let id: String
    let kind: WasmModuleKind
    let version: String
    let sha256: String
    let abiVersion: Int
    let entryStep: String?
    let source: String
    let hasRollback: Bool
}

enum WasmRegistryError: Error {
    case invalidID, invalidManifest, unsupportedABI, unsupportedCapability, unsupportedImport, hashMismatch, invalidWasm, notFound, ambiguousStep
}

struct RegisteredWasmStep: Sendable {
    let manifest: WasmModuleManifest
    let wasmData: Data
}

/// Each visible module is an atomically replaced symlink to an immutable
/// generation containing both current and previous pairs. Readers copy bytes
/// while isolated to the actor, so a swap cannot pair files from two generations.
actor WasmModuleRegistry {
    static let shared = WasmModuleRegistry()
    static let supportedCapabilities: Set<String> = ["image_info", "crop_resize", "yolo", "embedding", "encode_jxl", "cancel", "thermal"]
    static let maximumModuleBytes = HTTPRequestParser.maximumBodyBytes
    private let baseURL: URL
    private let bundled: [String: URL]
    private let files = FileManager.default

    init(baseURL: URL = URL.applicationSupportDirectory.appending(path: "modules"), bundled: [String: URL]? = nil) {
        self.baseURL = baseURL
        if let bundled { self.bundled = bundled }
        else {
            var modules: [String: URL] = [:]
            for id in ["ui", "analyze"] {
                if let url = Bundle.main.url(forResource: id, withExtension: "wasm") { modules[id] = url }
            }
            self.bundled = modules
        }
    }

    static func validID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func install(id: String, manifest: WasmModuleManifest, wasmData: Data) throws -> WasmModuleSummary {
        guard Self.validID(id), Self.validID(manifest.id), id == manifest.id else { throw WasmRegistryError.invalidID }
        guard manifest.abiVersion == 1 else { throw WasmRegistryError.unsupportedABI }
        guard (manifest.kind == .ui ? manifest.entryStep == nil : (manifest.entryStep.map { !$0.isEmpty } ?? false)),
              manifest.kind != .ui || manifest.requires.isEmpty else { throw WasmRegistryError.invalidManifest }
        guard Set(manifest.requires).isSubset(of: Self.supportedCapabilities) else { throw WasmRegistryError.unsupportedCapability }
        guard !wasmData.isEmpty, wasmData.count <= Self.maximumModuleBytes else { throw WasmRegistryError.invalidWasm }
        guard manifest.sha256 == Self.hash(wasmData) else { throw WasmRegistryError.hashMismatch }
        // Parsing avoids executing an untrusted start function during upload.
        do { _ = try parseWasm(bytes: Array(wasmData)) } catch { throw WasmRegistryError.invalidWasm }
        if manifest.kind != .ui { try VisionV1Imports.validate(wasmData) }
        let old = try readPair(id: id, name: "current")
        try publish(id: id, current: (manifest, wasmData), previous: old)
        return summary(manifest, source: "dynamic", rollback: old != nil)
    }

    func rollback(id: String) throws -> WasmModuleSummary {
        guard Self.validID(id) else { throw WasmRegistryError.invalidID }
        guard let previous = try readPair(id: id, name: "previous") else { throw WasmRegistryError.notFound }
        let current = try readPair(id: id, name: "current")
        try publish(id: id, current: previous, previous: current)
        return summary(previous.0, source: "dynamic", rollback: current != nil)
    }

    func remove(id: String) throws {
        guard Self.validID(id) else { throw WasmRegistryError.invalidID }
        let link = baseURL.appending(path: id)
        guard files.fileExists(atPath: link.path) else { throw WasmRegistryError.notFound }
        let target = try? files.destinationOfSymbolicLink(atPath: link.path)
        try files.removeItem(at: link)
        cleanup(target)
    }

    func dynamicData(id: String) -> Data? {
        guard Self.validID(id), let pair = try? readPair(id: id, name: "current") else { return nil }
        return pair.1
    }

    /// Resolve and copy the manifest and bytes together so an upload cannot
    /// replace the module between step selection and the execution snapshot.
    func module(forStep step: String) throws -> RegisteredWasmStep? {
        var match: RegisteredWasmStep?
        let entries = (try? files.contentsOfDirectory(atPath: baseURL.path)) ?? []
        for id in entries.sorted() where Self.validID(id) {
            guard let pair = try readPair(id: id, name: "current"),
                  pair.0.kind != .ui, pair.0.entryStep == step else { continue }
            guard match == nil else { throw WasmRegistryError.ambiguousStep }
            match = RegisteredWasmStep(manifest: pair.0, wasmData: pair.1)
        }
        return match
    }

    func list() -> [WasmModuleSummary] {
        var result: [String: WasmModuleSummary] = [:]
        for (id, url) in bundled where Self.validID(id) {
            guard let data = try? Data(contentsOf: url), data.count <= Self.maximumModuleBytes else { continue }
            let manifest = WasmModuleManifest(id: id, kind: id == "ui" ? .ui : .analyzer,
                abiVersion: 1, version: "bundled", sha256: Self.hash(data), entryStep: nil, requires: [])
            result[id] = summary(manifest, source: "bundled", rollback: false)
        }
        let entries = (try? files.contentsOfDirectory(atPath: baseURL.path)) ?? []
        for id in entries where Self.validID(id) {
            guard let current = try? readPair(id: id, name: "current") else { continue }
            let previous = (try? readPair(id: id, name: "previous")) != nil
            result[id] = summary(current.0, source: "dynamic", rollback: previous)
        }
        return result.values.sorted { $0.id < $1.id }
    }

    private func summary(_ manifest: WasmModuleManifest, source: String, rollback: Bool) -> WasmModuleSummary {
        WasmModuleSummary(id: manifest.id, kind: manifest.kind, version: manifest.version, sha256: manifest.sha256,
                          abiVersion: manifest.abiVersion, entryStep: manifest.entryStep, source: source, hasRollback: rollback)
    }

    private func readPair(id: String, name: String) throws -> (WasmModuleManifest, Data)? {
        let folder = baseURL.appending(path: id)
        let manifestURL = folder.appending(path: "\(name).manifest.json")
        guard files.fileExists(atPath: manifestURL.path) else { return nil }
        let manifest = try JSONDecoder().decode(WasmModuleManifest.self, from: Data(contentsOf: manifestURL))
        let data = try Data(contentsOf: folder.appending(path: "\(name).wasm"))
        guard manifest.id == id, data.count <= Self.maximumModuleBytes, Self.hash(data) == manifest.sha256 else {
            throw WasmRegistryError.invalidManifest
        }
        return (manifest, data)
    }

    private func publish(id: String, current: (WasmModuleManifest, Data), previous: (WasmModuleManifest, Data)?) throws {
        let versions = baseURL.appending(path: ".versions")
        try files.createDirectory(at: versions, withIntermediateDirectories: true)
        let name = UUID().uuidString
        let generation = versions.appending(path: name)
        try files.createDirectory(at: generation, withIntermediateDirectories: false)
        let temporaryLink = baseURL.appending(path: ".link-\(name)")
        var committed = false
        defer {
            try? files.removeItem(at: temporaryLink)
            if !committed { try? files.removeItem(at: generation) }
        }
        func write(_ pair: (WasmModuleManifest, Data), _ label: String) throws {
            try pair.1.write(to: generation.appending(path: "\(label).wasm"), options: .atomic)
            try JSONEncoder().encode(pair.0).write(to: generation.appending(path: "\(label).manifest.json"), options: .atomic)
        }
        try write(current, "current")
        if let previous { try write(previous, "previous") }
        let link = baseURL.appending(path: id)
        let old = try? files.destinationOfSymbolicLink(atPath: link.path)
        try files.createSymbolicLink(atPath: temporaryLink.path, withDestinationPath: ".versions/\(name)")
        guard rename(temporaryLink.path, link.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        committed = true
        cleanup(old)
    }

    private func cleanup(_ target: String?) {
        guard let target, target.hasPrefix(".versions/"), UUID(uuidString: String(target.dropFirst(10))) != nil else { return }
        try? files.removeItem(at: baseURL.appending(path: target))
    }
}
