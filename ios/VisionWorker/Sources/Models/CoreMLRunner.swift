import Foundation
import CoreML

protocol ImageInference: ModelCache {
    func run(imageData: Data, metadata: ImageMetadata, selection: PipelineSelection) async throws -> InferenceResult
    func run(imageData: Data, metadata: ImageMetadata, selection: PipelineSelection, shared: RequestImage) async throws -> InferenceResult
}

extension ImageInference {
    func run(imageData: Data, metadata: ImageMetadata, selection: PipelineSelection, shared: RequestImage) async throws -> InferenceResult {
        try await run(imageData: imageData, metadata: metadata, selection: selection)
    }
}

/// MLModel and its single cache slot are confined to this serial queue. Only
/// identity/cancellation generations cross queues, protected by the lock. This
/// keeps /health and cancellation responsive while prediction is synchronous.
final class CoreMLRunner: ImageInference, @unchecked Sendable {
    private let queue = DispatchQueue(label: "br.com.visionworker.coreml", qos: .utility)
    private let lock = NSLock()
    private var identity: String?
    private var activity = ModelObservation()
    private var generation: UInt64 = 0
    private var model: MLModel? // queue only
    private var compiledArtifact: URL? // queue only
    private var manifest: ModelManifest? // queue only
    private let directory: URL
    private let resources: @Sendable () -> ResourceSample

    init(directory: URL = URL.documentsDirectory.appending(path: "models"),
         resources: @escaping @Sendable () -> ResourceSample = ResourceMonitor.sample) {
        self.directory = directory
        self.resources = resources
    }
    var activeModel: String? { get async { lock.withLock { identity } } }
    var observation: ModelObservation {
        get async { lock.withLock { var value = activity; value.activeModel = identity; return value } }
    }
    func reportActivity(_ phase: ExecutionPhase, model: String?) {
        lock.withLock {
            activity.phase = phase
            activity.requestedModel = model
            if phase == .metadata { activity.lastSlotAccess = nil }
        }
    }

    func releaseActiveModel() async {
        lock.withLock { generation &+= 1 }
        await withCheckedContinuation { continuation in
            queue.async { [self] in clear(); continuation.resume() }
        }
    }
    private func clear() {
        model = nil
        if let compiledArtifact { try? FileManager.default.removeItem(at: compiledArtifact) }
        compiledArtifact = nil
        manifest = nil
        lock.withLock { identity = nil }
    }
    private func check(_ cancelled: CancellationFlag, generation expected: UInt64) throws {
        guard !cancelled.value else { throw CancellationError() }
        guard lock.withLock({ generation == expected }) else {
            throw WorkerRejection(code: "model_released", message: "Cache liberado por ciclo de vida ou pressão de memória.", retryAfter: 2)
        }
        let sample = resources()
        guard !sample.thermal.requiresConservation, sample.availableMemoryBytes >= WorkerStateMachine.lowMemoryBytes else {
            throw WorkerRejection(code: "conserving", message: "Core ML suspenso por pressão térmica/memória.", retryAfter: 2)
        }
    }
    func run(imageData: Data, metadata: ImageMetadata, selection: PipelineSelection) async throws -> InferenceResult {
        try await run(imageData: imageData, metadata: metadata, selection: selection,
                      shared: RequestImage(data: imageData, metadata: metadata))
    }
    func run(imageData: Data, metadata: ImageMetadata, selection: PipelineSelection, shared: RequestImage) async throws -> InferenceResult {
        let cancellation = CancellationFlag()
        let expected = lock.withLock { generation }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    let result: Result<InferenceResult, Error> = autoreleasepool {
                        do { return .success(try execute(imageData, metadata: metadata, selection: selection, cancellation: cancellation, generation: expected, shared: shared)) }
                        catch { clear(); return .failure(error) }
                    }
                    continuation.resume(with: result)
                }
            }
        } onCancel: { cancellation.cancel() }
    }
    private func execute(_ data: Data, metadata: ImageMetadata, selection: PipelineSelection,
                         cancellation: CancellationFlag, generation: UInt64, shared: RequestImage) throws -> InferenceResult {
        var result = InferenceResult()
        var measuredStage: (ExecutionPhase, UInt64)?
        func finishStage() {
            guard let (phase, start) = measuredStage else { return }
            let duration = elapsed(start)
            switch phase {
            case .loading: result.loadMS += duration
            case .preparing: result.decodeMS += duration
            case .inferring: result.inferMS += duration
            default: break
            }
            measuredStage = nil
        }
        func startStage(_ phase: ExecutionPhase) {
            finishStage()
            measuredStage = (phase, DispatchTime.now().uptimeNanoseconds)
        }
        reportActivity(.validating, model: nil)
        defer { finishStage(); reportActivity(.idle, model: nil) }
        // Preflight every file before performing any model work. Missing models
        // fail the request explicitly; no fabricated or partially labelled vectors.
        do {
            for role in selection.models { _ = try readManifest(role) }
            for role in selection.models {
                try autoreleasepool {
                    try check(cancellation, generation: generation)
                    startStage(.loading)
                    reportActivity(.validating, model: role)
                    let descriptor = try readManifest(role)
                    let previousRole = manifest?.role
                    // Release before every switch, never retain two MLModel instances.
                    if manifest?.role != role {
                        reportActivity(.loading, model: role)
                        clear()
                        let base = directory.appending(path: role, directoryHint: .isDirectory)
                        let compiled = base.appending(path: "model.mlmodelc", directoryHint: .isDirectory)
                        let package = base.appending(path: "model.mlpackage", directoryHint: .isDirectory)
                        let url: URL
                        if FileManager.default.fileExists(atPath: compiled.path) { url = compiled }
                        else { url = try MLModel.compileModel(at: package) }
                        if url != compiled { compiledArtifact = url }
                        let configuration = MLModelConfiguration()
                        configuration.computeUnits = .all
                        model = try MLModel(contentsOf: url, configuration: configuration)
                        manifest = descriptor
                        lock.withLock { identity = role }
                    }
                    let access = SlotAccess(model: role, disposition: previousRole == role ? .reused : (previousRole == nil ? .loaded : .switched))
                    result.cacheEvents.append(access)
                    lock.withLock { activity.lastSlotAccess = access }
                    finishStage()
                    try check(cancellation, generation: generation)
                    guard let model else { throw InferenceError(code: "model_load_failed", message: "Modelo indisponível: \(role).") }
                    guard metadata.width > 0, metadata.height > 0, metadata.width <= 40_000_000 / metadata.height else {
                        throw InferenceError(code: "image_too_large", message: "Inferência limitada a 40 megapixels.")
                    }
                    let workingBytes = UInt64(metadata.width) * UInt64(metadata.height) * 16 + WorkerStateMachine.lowMemoryBytes
                    guard resources().availableMemoryBytes > workingBytes else {
                        throw WorkerRejection(code: "conserving", message: "Memória disponível insuficiente para o bitmap e margem do worker.", retryAfter: 2)
                    }
                    startStage(.preparing)
                    reportActivity(.preparing, model: role)
                    let image = try ImagePreprocessor.decode(data, metadata: metadata, draftSize: role == "danbooru" ? descriptor.size : nil, shared: shared)
                    guard max(image.width, image.height) <= 6_324 else {
                        throw InferenceError(code: "image_too_large", message: "Lado da imagem decodificada excede orçamento de pré-processamento.")
                    }
                    let tensor = ImagePreprocessor.tensor(image, role: role, size: descriptor.size)
                    let shape = role == "danbooru" ? [1, descriptor.size, descriptor.size, 3] : [1, 3, descriptor.size, descriptor.size]
                    guard let input = model.modelDescription.inputDescriptionsByName[descriptor.input]?.multiArrayConstraint,
                          input.shape.map(\.intValue) == shape,
                          model.modelDescription.outputDescriptionsByName[descriptor.output]?.type == .multiArray else {
                        throw InferenceError(code: "invalid_model_shape", message: "Tensor/modelo incompatível: \(role).")
                    }
                    let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
                    // A freshly allocated MLMultiArray is contiguous; do not reinterpret
                    // arbitrary model outputs, whose strides and type may differ.
                    let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: tensor.count)
                    tensor.withUnsafeBufferPointer { source in pointer.update(from: source.baseAddress!, count: source.count) }
                    finishStage()
                    try check(cancellation, generation: generation)
                    startStage(.inferring)
                    reportActivity(.inferring, model: role)
                    let provider = try MLDictionaryFeatureProvider(dictionary: [descriptor.input: MLFeatureValue(multiArray: array)])
                    result.executedModels.append(role)
                    let prediction = try model.prediction(from: provider)
                    guard let output = prediction.featureValue(for: descriptor.output)?.multiArrayValue,
                          output.count <= 100_000 else {
                        throw InferenceError(code: "invalid_model_output", message: "Saída incompatível: \(role).")
                    }
                    let values = (0..<output.count).map { output[$0].floatValue }
                    if role == "danbooru" {
                        let (tags, ratings) = try InferencePostprocessing.tagging(values, labels: descriptor.labels ?? [])
                        if selection.steps.contains("tags") { result.tags = tags }
                        if selection.steps.contains("rating") { result.ratings = ratings }
                    } else {
                        let vector = role == "dino" ? Array(values.prefix(768)) : values
                        result.embeddings[role] = EmbeddingResult(model: descriptor.modelID, vector: try InferencePostprocessing.embedding(vector))
                    }
                    finishStage()
                    try check(cancellation, generation: generation)
                }
            }
        } catch {
            finishStage()
            let cause: any Error
            if error is InferenceError || error is WorkerRejection || error is CancellationError { cause = error }
            else { cause = InferenceError(code: "coreml_failed", message: "Falha ao compilar, carregar ou executar o modelo Core ML.") }
            throw InferenceExecutionFailure(cause: cause, executedModels: result.executedModels, summary: result.summary)
        }
        return result
    }
    private func readManifest(_ role: String) throws -> ModelManifest {
        let base = directory.appending(path: role, directoryHint: .isDirectory)
        let url = base.appending(path: "manifest.json")
        guard FileManager.default.fileExists(atPath: url.path),
              ["model.mlmodelc", "model.mlpackage"].contains(where: { FileManager.default.fileExists(atPath: base.appending(path: $0).path) }) else {
            throw InferenceError(code: "model_missing", message: "Instale models/\(role)/manifest.json e model.mlpackage ou model.mlmodelc.", status: 503)
        }
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8 * 1_024 * 1_024 else {
            throw InferenceError(code: "invalid_model_manifest", message: "Manifest excede 8 MiB.")
        }
        let descriptor: ModelManifest
        do { descriptor = try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: url)) }
        catch { throw InferenceError(code: "invalid_model_manifest", message: "Manifest ilegível: \(role).") }
        try descriptor.validate(role: role)
        return descriptor
    }
    private func elapsed(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var value: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}
