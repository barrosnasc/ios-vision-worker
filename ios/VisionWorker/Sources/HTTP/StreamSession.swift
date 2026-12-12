import Foundation

actor StreamSession {
    typealias Execute = @Sendable (Data, UUID, PipelineSelection) async throws -> JobResponse
    private let execute: Execute
    private let activeModels: @Sendable () async -> [String]
    private let pipelineSteps: @Sendable () async -> Set<String>
    private let dynamicModelsProvider: @Sendable () async -> [String: String]
    private let send: @Sendable (Data) -> Void
    private let sessionID = UUID()
    private var configuration: StreamConfiguration?
    private var buffer: StreamBuffer?
    private var task: Task<Void, Never>?
    private var closed = false
    private var configuring = false
    private var dynamicSteps: Set<String> = []
    private var dynamicModels: [String: String] = [:]

    init(worker: WorkerService, send: @escaping @Sendable (Data) -> Void) {
        self.execute = { data, id, selection in try await worker.run(imageData: data, id: id, selection: selection) }
        self.activeModels = { await worker.residentModels() }
        self.pipelineSteps = {
            let modules = await worker.moduleRegistry.list()
            return Set(modules.filter { $0.source == "dynamic" && $0.kind == .pipeline }.compactMap(\.entryStep))
        }
        self.dynamicModelsProvider = { await worker.modelSelectionKinds() }
        self.send = send
    }
    init(execute: @escaping Execute, activeModels: @escaping @Sendable () async -> [String] = { [] },
         pipelineSteps: @escaping @Sendable () async -> Set<String> = { [] },
         dynamicModels: @escaping @Sendable () async -> [String: String] = { [:] },
         send: @escaping @Sendable (Data) -> Void) {
        self.execute = execute; self.activeModels = activeModels; self.pipelineSteps = pipelineSteps; self.dynamicModelsProvider = dynamicModels; self.send = send
    }
    func disconnect() { closed = true; buffer?.clear(); task?.cancel(); task = nil }
    func receive(opcode: UInt8, payload: Data) async {
        guard !closed else { return }
        var frameID: UInt64?
        do {
            if opcode == 1 {
                guard configuration == nil, !configuring else { throw StreamFailure(code: "already_configured") }
                configuring = true
                defer { configuring = false }
                let config = try JSONDecoder().decode(StreamConfiguration.self, from: payload)
                let steps = await pipelineSteps()
                let availableModels = await dynamicModelsProvider()
                guard !closed else { return }
                try config.validate(dynamicSteps: steps, dynamicModels: availableModels)
                dynamicSteps = steps
                dynamicModels = availableModels
                configuration = config
                buffer = StreamBuffer(mode: config.mode, capacity: config.max_in_flight)
                let models = await activeModels()
                guard !closed else { return }
                struct Ready: Encodable { let type = "ready"; let session_id: UUID; let mode: String; let credits: Int; let active_models: [String] }
                emit(Ready(session_id: sessionID, mode: config.mode, credits: config.max_in_flight, active_models: models))
                return
            }
            guard opcode == 2 else { throw StreamFailure(code: "unsupported_message") }
            let frame = try StreamFrame.parse(payload)
            frameID = frame.id
            guard let configuration else { throw StreamFailure(code: "configure_required") }
            if frame.type == 2 {
                if buffer?.cancelPending(frame.id) == true { error(frame.id, code: "cancelled") }
                else if buffer?.active?.id == frame.id { task?.cancel() }
                else { error(frame.id, code: "frame_not_found") }
                return
            }
            _ = try configuration.selection(for: frame, dynamicSteps: dynamicSteps, dynamicModels: dynamicModels)
            try buffer?.offer(frame)
            startIfNeeded()
        } catch let failure as StreamFailure { error(frameID, code: failure.code, retryable: failure.retryable) }
        catch let failure as InferenceError { error(frameID, code: failure.code) }
        catch { self.error(frameID, code: "invalid_message") }
    }
    private func startIfNeeded() {
        guard !closed, task == nil, let frame = buffer?.active, let configuration else { return }
        let execute = self.execute
        let dynamicSteps = self.dynamicSteps
        let dynamicModels = self.dynamicModels
        task = Task { [weak self] in
            let result: Result<JobResponse, Error>
            do {
                let selection = try configuration.selection(for: frame, dynamicSteps: dynamicSteps, dynamicModels: dynamicModels)
                let output = try await execute(frame.image, UUID(), selection)
                try Task.checkCancellation()
                result = .success(output)
            } catch { result = .failure(error) }
            await self?.complete(frame: frame, result: result)
        }
    }
    private func complete(frame: StreamFrame, result: Result<JobResponse, Error>) {
        guard !closed else { return }
        task = nil
        buffer?.finish()
        let dropped = buffer?.takeDropped() ?? 0
        switch result {
        case .success(let output):
            struct Detection: Encodable {
                let label: String; let class_id: Int; let confidence: Float
                let bbox_norm: DetectionBox; let bbox_px: DetectionBox?
            }
            struct Cascade: Encodable { let parent_index: Int; let detections: [Detection] }
            func detections(_ values: [ObjectDetection]) -> [Detection] {
                values.map { Detection(label: $0.label, class_id: $0.classID, confidence: $0.confidence,
                    bbox_norm: $0.bboxNorm, bbox_px: frame.flags & 2 != 0 ? $0.bboxPx : nil) }
            }
            struct Response: Encodable {
                let type = "result"
                let frame_id: UInt64; let sent_at_ms: UInt64; let credits: Int; let dropped_since_last: Int
                let model_role: String; let detections: [Detection]?; let cascade_detections: [Cascade]?
                let embedding: [Float]?; let timings: [String: Double]
                let plugin_outputs: [WasmPluginOutput]?
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - frame.receivedAt) / 1_000_000
            let localWait = max(0, elapsed - output.metrics.totalMS)
            emit(Response(frame_id: frame.id, sent_at_ms: frame.sentAtMS, credits: buffer?.credits ?? 0,
                dropped_since_last: dropped, model_role: configuration!.model_role,
                detections: output.detections.map(detections),
                cascade_detections: output.cascadeDetections?.map { Cascade(parent_index: $0.parentIndex, detections: detections($0.detections)) },
                embedding: output.embeddings[configuration!.model_role]?.vector,
                timings: ["queue_ms": output.metrics.queueWaitMS + localWait, "decode_ms": output.metrics.decodeMS,
                    "inference_ms": output.metrics.inferMS, "postprocess_ms": output.metrics.postprocessMS, "total_ms": elapsed],
                plugin_outputs: output.pluginOutputs))
        case .failure(let failure):
            if let rejection = failure as? WorkerRejection {
                error(frame.id, code: rejection.code == "conserving" ? "conserving_resources" : rejection.code, retryable: true, dropped: dropped)
            } else if failure is CancellationError || (failure as? JobControlError) != nil {
                error(frame.id, code: "cancelled", dropped: dropped)
            } else {
                error(frame.id, code: (failure as? InferenceError)?.code ?? (failure as? StreamFailure)?.code ??
                    (failure is PipelineError ? "invalid_image" : "pipeline_failed"), dropped: dropped)
            }
        }
        startIfNeeded()
    }
    private func error(_ id: UInt64?, code: String, retryable: Bool = false, dropped: Int = 0) {
        struct Response: Encodable {
            let type = "error"; let frame_id: UInt64?; let code: String; let retryable: Bool; let credits: Int; let dropped_since_last: Int
        }
        emit(Response(frame_id: id, code: code, retryable: retryable, credits: buffer?.credits ?? 0, dropped_since_last: dropped))
    }
    private func emit<T: Encodable>(_ value: T) {
        guard !closed, let data = try? JSONEncoder().encode(value) else { return }
        send(data)
    }
}
