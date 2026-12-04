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

/// MLModels and their residency budget are confined to this serial queue. Only
/// identity/cancellation generations cross queues, protected by the lock. This
/// keeps /health and cancellation responsive while prediction is synchronous.
final class CoreMLRunner: ImageInference, @unchecked Sendable {
    private let queue = DispatchQueue(label: "br.com.visionworker.coreml", qos: .utility)
    private let catalogQueue = DispatchQueue(label: "br.com.visionworker.model-catalog", qos: .utility)
    private let lock = NSLock()
    private var identity: String?
    private var activity = ModelObservation()
    private var generation: UInt64 = 0
    private var model: MLModel? // queue only
    private var compiledArtifact: URL? // queue only
    private var slotRequestedCompute: DetectionOptions.Compute?
    private var slotCompute: DetectionOptions.Compute?
    private var slotFallback = false
    private var manifest: ModelManifest? // queue only
    private struct Resident {
        let model: MLModel
        let artifact: URL?
        let manifest: ModelManifest
        let requested: DetectionOptions.Compute
        let compute: DetectionOptions.Compute
        let fallback: Bool
    }
    private var residents: [String: Resident] = [:] // inference queue only
    private let directory: URL
    private let resources: @Sendable () -> ResourceSample

    init(directory: URL = URL.documentsDirectory.appending(path: "models"),
         resources: @escaping @Sendable () -> ResourceSample = ResourceMonitor.sample) {
        self.directory = directory
        self.resources = resources
    }
    var activeModel: String? { get async { lock.withLock { identity } } }
    var activeModels: [String] { get async { lock.withLock { activity.activeModels } } }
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

    func modelCatalog() async -> [YOLOModelStatus] {
        await withCheckedContinuation { continuation in
            catalogQueue.async { [self] in
                let catalog = YOLOMetadata.roles.map { role in
                    do {
                        let descriptor = try YOLOMetadata.read(directory: directory, role: role)
                        return YOLOModelStatus(role: role, installed: true, status: descriptor.status,
                            coremlVerified: descriptor.coremlVerified, simulationPassed: descriptor.simulationPassed, classNames: descriptor.classNames)
                    } catch let error as InferenceError {
                        return YOLOModelStatus(role: role, installed: false, status: error.code)
                    } catch { return YOLOModelStatus(role: role, installed: false, status: "invalid_model_metadata") }
                }
                continuation.resume(returning: catalog)
            }
        }
    }
    func releaseActiveModel() async {
        lock.withLock { generation &+= 1 }
        await withCheckedContinuation { continuation in
            queue.async { [self] in clear(); continuation.resume() }
        }
    }
    private func evict(_ roles: [String]) {
        for role in roles {
            if let resident = residents.removeValue(forKey: role), let url = resident.artifact {
                try? FileManager.default.removeItem(at: url)
            }
            lock.withLock {
                activity.evictionEvents.append(SlotAccess(model: role, disposition: .evicted))
                activity.evictionEvents = Array(activity.evictionEvents.suffix(64))
            }
        }
        lock.withLock { activity.activeModels = residents.keys.sorted() }
    }
    private func select(_ role: String) {
        guard let resident = residents[role] else { return }
        model = resident.model; compiledArtifact = resident.artifact; manifest = resident.manifest
        slotRequestedCompute = resident.requested; slotCompute = resident.compute; slotFallback = resident.fallback
        lock.withLock {
            identity = role; activity.coremlVerified = resident.manifest.detection?.coremlVerified ?? true
            activity.modelStatus = resident.manifest.detection?.status ?? "verified"
            activity.computeUnits = resident.compute.rawValue
        }
    }
    private func clear() {
        evict(Array(residents.keys))
        model = nil
        if let compiledArtifact { try? FileManager.default.removeItem(at: compiledArtifact) }
        compiledArtifact = nil
        manifest = nil
        slotRequestedCompute = nil; slotCompute = nil; slotFallback = false
        lock.withLock {
            identity = nil; activity.coremlVerified = nil; activity.modelStatus = nil; activity.computeUnits = nil
        }
    }
    private func check(_ cancelled: CancellationFlag, generation expected: UInt64) throws {
        guard !cancelled.value else { throw CancellationError() }
        guard lock.withLock({ generation == expected }) else {
            throw WorkerRejection(code: "model_released", message: "Cache liberado por ciclo de vida ou pressão de memória.", retryAfter: 2)
        }
        let sample = resources()
        guard !sample.thermal.requiresConservation, sample.availableMemoryBytes >= WorkerStateMachine.lowMemoryBytes,
              (sample.processMemoryBytes ?? 0) < ModelBudget.processMemoryCeilingBytes else {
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
            case .postprocessing: result.postprocessMS += duration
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
            if let cascade = selection.cascadeRole { _ = try readManifest(cascade) }
            for role in selection.models {
                try autoreleasepool {
                    try check(cancellation, generation: generation)
                    startStage(.loading)
                    reportActivity(.validating, model: role)
                    let descriptor = try readManifest(role)
                    let previousRole = manifest?.role
                    select(role)
                    let desired: DetectionOptions.Compute = descriptor.detection == nil ? .all : selection.detectionOptions.compute
                    let changed = manifest?.role != role || slotRequestedCompute != desired ||
                        manifest?.detection?.status != descriptor.detection?.status || manifest?.detection?.classNames != descriptor.detection?.classNames ||
                        manifest?.detection?.packageSHA256 != descriptor.detection?.packageSHA256 ||
                        (descriptor.detection != nil && slotCompute.map { !selection.detectionOptions.acceptsCachedCompute($0) } == true)
                    if changed {
                        reportActivity(.loading, model: role)
                        do { try load(descriptor, compute: desired, requested: desired) }
                        catch {
                            guard descriptor.detection != nil, desired != .cpuOnly, selection.detectionOptions.fallbackCPU else { throw error }
                            try check(cancellation, generation: generation)
                            try load(descriptor, compute: .cpuOnly, requested: desired, fallback: true)
                        }
                    }
                    let access = SlotAccess(model: role, disposition: !changed ? .reused : (previousRole == nil ? .loaded : .switched),
                                           computeUnits: slotCompute?.rawValue, fallbackCPU: slotFallback)
                    result.cacheEvents.append(access)
                    lock.withLock { activity.lastSlotAccess = access; if !changed { activity.slotMetrics.reused() } }
                    finishStage()
                    try check(cancellation, generation: generation)
                    guard model != nil else { throw InferenceError(code: "model_load_failed", message: "Modelo indisponível: \(role).") }
                    guard metadata.width > 0, metadata.height > 0, metadata.width <= 40_000_000 / metadata.height else {
                        throw InferenceError(code: "image_too_large", message: "Inferência limitada a 40 megapixels.")
                    }
                    let workingBytes = UInt64(metadata.width) * UInt64(metadata.height) * 16 + WorkerStateMachine.lowMemoryBytes
                    let budgetSample = resources()
                    guard budgetSample.availableMemoryBytes > workingBytes,
                          workingBytes < ModelBudget.processMemoryCeilingBytes,
                          (budgetSample.processMemoryBytes ?? 0) < ModelBudget.processMemoryCeilingBytes - workingBytes else {
                        throw WorkerRejection(code: "conserving", message: "Memória disponível insuficiente para o bitmap e margem do worker.", retryAfter: 2)
                    }
                    startStage(.preparing)
                    reportActivity(.preparing, model: role)
                    let image = try ImagePreprocessor.decode(data, metadata: metadata, draftSize: role == "danbooru" ? descriptor.size : nil, shared: shared)
                    guard max(image.width, image.height) <= 6_324 else {
                        throw InferenceError(code: "image_too_large", message: "Lado da imagem decodificada excede orçamento de pré-processamento.")
                    }
                    try check(cancellation, generation: generation)
                    let tensor: [Float]
                    var geometry: LetterboxGeometry?
                    if descriptor.detection != nil {
                        let prepared = try YOLOPreprocessor.tensor(image) { try self.check(cancellation, generation: generation) }
                        tensor = prepared.0; geometry = prepared.1
                    } else { tensor = ImagePreprocessor.tensor(image, role: role, size: descriptor.size) }
                    let shape = role == "danbooru" ? [1, descriptor.size, descriptor.size, 3] : [1, 3, descriptor.size, descriptor.size]
                    guard let input = model?.modelDescription.inputDescriptionsByName[descriptor.input]?.multiArrayConstraint,
                          input.shape.map(\.intValue) == shape,
                          model?.modelDescription.outputDescriptionsByName[descriptor.output]?.type == .multiArray else {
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
                    let prediction: any MLFeatureProvider
                    do { prediction = try autoreleasepool { try model!.prediction(from: provider) } }
                    catch {
                        guard descriptor.detection != nil, slotCompute != .cpuOnly, selection.detectionOptions.fallbackCPU else { throw error }
                        finishStage()
                        try check(cancellation, generation: generation)
                        startStage(.loading)
                        reportActivity(.loading, model: role)
                        try load(descriptor, compute: .cpuOnly, requested: desired, fallback: true)
                        let fallback = SlotAccess(model: role, disposition: .switched, computeUnits: "cpu_only", fallbackCPU: true)
                        result.cacheEvents.append(fallback)
                        lock.withLock { activity.lastSlotAccess = fallback }
                        finishStage()
                        try check(cancellation, generation: generation)
                        startStage(.inferring)
                        reportActivity(.inferring, model: role)
                        prediction = try autoreleasepool { try model!.prediction(from: provider) }
                    }
                    finishStage()
                    try check(cancellation, generation: generation) // synchronous prediction has now drained
                    startStage(.postprocessing)
                    reportActivity(.postprocessing, model: role)
                    guard let output = prediction.featureValue(for: descriptor.output)?.multiArrayValue,
                          output.count <= (descriptor.detection == nil ? 100_000 : 705_600) else {
                        throw InferenceError(code: "invalid_model_output", message: "Saída incompatível: \(role).")
                    }
                    if let detection = descriptor.detection, let geometry {
                        result.detections = try YOLOPostprocessor.detections(output, labels: detection.classNames, geometry: geometry,
                            options: selection.detectionOptions) { try self.check(cancellation, generation: generation) }
                        result.modelRole = role; result.coremlVerified = detection.coremlVerified
                        result.modelStatus = detection.status; result.detectionGeometry = geometry
                    } else {
                        let values = (0..<output.count).map { output[$0].floatValue }
                        if role == "danbooru" {
                            let (tags, ratings) = try InferencePostprocessing.tagging(values, labels: descriptor.labels ?? [])
                            if selection.steps.contains("tags") { result.tags = tags }
                            if selection.steps.contains("rating") { result.ratings = ratings }
                        } else {
                            let vector = role == "dino" ? Array(values.prefix(768)) : values
                            result.embeddings[role] = EmbeddingResult(model: descriptor.modelID, vector: try InferencePostprocessing.embedding(vector))
                        }
                    }
                    finishStage()
                    try check(cancellation, generation: generation)
                }
            }
            try check(cancellation, generation: generation) // before returning data to response assembly
        } catch {
            finishStage()
            let cause: any Error
            if error is InferenceError || error is WorkerRejection || error is CancellationError { cause = error }
            else { cause = InferenceError(code: "coreml_failed", message: "Falha ao compilar, carregar ou executar o modelo Core ML.") }
            throw InferenceExecutionFailure(cause: cause, executedModels: result.executedModels, summary: result.summary)
        }
        return result
    }
    private func load(_ descriptor: ModelManifest, compute: DetectionOptions.Compute,
                      requested: DetectionOptions.Compute, fallback: Bool = false) throws {
        // Never return an MLModel outside this queue. Heavy models stay exclusive.
        let loadStart = DispatchTime.now().uptimeNanoseconds
        // Drop selected references before eviction/loading, including compiled artifacts.
        if let compiledArtifact, !residents.values.contains(where: { $0.artifact == compiledArtifact }) {
            try? FileManager.default.removeItem(at: compiledArtifact)
        }
        model = nil; manifest = nil; compiledArtifact = nil
        evict(ModelBudget.evictions(residents: Array(residents.keys), loading: descriptor.role))
        lock.withLock { identity = nil }
        let sample = resources()
        if ModelBudget.isLight(descriptor.role) {
            let allowance = ModelBudget.lightModelAllowanceBytes
            guard UInt64(residents.count + 1) * allowance <= ModelBudget.cacheMemoryBudgetBytes,
                  sample.availableMemoryBytes > allowance + WorkerStateMachine.lowMemoryBytes,
                  (sample.processMemoryBytes ?? 0) < ModelBudget.processMemoryCeilingBytes - allowance else {
                throw WorkerRejection(code: "conserving", message: "Sem margem para carregar modelo leve.", retryAfter: 2)
            }
        }
        let base = directory.appending(path: descriptor.role, directoryHint: .isDirectory)
        let compiled = base.appending(path: "model.mlmodelc", directoryHint: .isDirectory)
        let package = base.appending(path: "model.mlpackage", directoryHint: .isDirectory)
        let url: URL
        if FileManager.default.fileExists(atPath: compiled.path) { url = compiled }
        else { url = try MLModel.compileModel(at: package) }
        if url != compiled { compiledArtifact = url }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = compute.units
        model = try autoreleasepool { try MLModel(contentsOf: url, configuration: configuration) }
        if let detection = descriptor.detection {
            guard let input = model?.modelDescription.inputDescriptionsByName[descriptor.input]?.multiArrayConstraint,
                  input.shape.map(\.intValue) == detection.inputShape, input.dataType == .float32,
                  let output = model?.modelDescription.outputDescriptionsByName[descriptor.output]?.multiArrayConstraint,
                  output.shape.map(\.intValue) == detection.outputShape, output.dataType == .float32 else {
                clear()
                throw InferenceError(code: "invalid_model_shape", message: "Assinatura YOLO incompatível com metadata.json.")
            }
        }
        manifest = descriptor; slotRequestedCompute = requested; slotCompute = compute; slotFallback = fallback
        residents[descriptor.role] = Resident(model: model!, artifact: compiledArtifact, manifest: descriptor,
            requested: requested, compute: compute, fallback: fallback)
        lock.withLock {
            activity.activeModels = residents.keys.sorted()
            activity.slotMetrics.loaded(model: descriptor.role, milliseconds: Double(DispatchTime.now().uptimeNanoseconds - loadStart) / 1_000_000)
            identity = descriptor.role
            activity.coremlVerified = descriptor.detection?.coremlVerified ?? true
            activity.modelStatus = descriptor.detection?.status ?? "verified"
            activity.computeUnits = compute.rawValue
        }
    }
    private func readManifest(_ role: String) throws -> ModelManifest {
        if YOLOMetadata.roles.contains(role) {
            let detection = try YOLOMetadata.read(directory: directory, role: role)
            return ModelManifest(schema: 1, role: role, modelID: role, input: detection.inputName, output: detection.outputName,
                                 size: 640, labels: nil, parityCosine: nil, detection: detection)
        }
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
