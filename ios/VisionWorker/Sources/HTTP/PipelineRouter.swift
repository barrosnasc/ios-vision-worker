import Foundation

enum PipelineRouter {
    static func route(_ request: HTTPRequest, worker: WorkerService) async -> HTTPResponse {
        if let response = await modelRoute(request, worker: worker) { return response }
        if let response = await moduleRoute(request, registry: worker.moduleRegistry) { return response }
        if let response = await cancelRoute(request, worker: worker) { return response }
        switch (request.method, request.path) {
        case ("GET", "/health"):
            return .json(await worker.snapshot())
        case ("GET", "/pipelines/jobs"):
            return .json(await worker.activeJobs())
        case ("POST", "/pipelines/estimate"):
            struct Input: Decodable {
                let input_bytes: Int
                var models: [String]?
                var steps: [String]?
                var thumb_max_size: Int?
                var thumb_quality: Double?
            }
            guard let input = try? JSONDecoder().decode(Input.self, from: request.body),
                  (1...HTTPRequestParser.maximumBodyBytes).contains(input.input_bytes) else {
                return .failure(400, code: "invalid_input_bytes", message: "Informe input_bytes entre 1 e 12 MiB.")
            }
            do {
                let modules = await worker.moduleRegistry.list()
                let dynamic = Set(modules.filter { $0.source == "dynamic" && $0.kind != .ui }.compactMap(\.entryStep))
                let models = await worker.modelSelectionKinds()
                var selection = try PipelineSelection.parse(models: input.models?.joined(separator: ","), steps: input.steps?.joined(separator: ","), dynamicSteps: dynamic, dynamicModels: models)
                selection.thumbnailOptions = ThumbnailOptions(maxSize: input.thumb_max_size ?? 512, quality: input.thumb_quality ?? 0.82)
                try selection.thumbnailOptions.validate()
                return .json(await worker.estimate(inputBytes: input.input_bytes, selection: selection))
            } catch let error as InferenceError { return .failure(error.status, code: error.code, message: error.message) }
            catch { return .failure(400, code: "invalid_selection", message: "Seleção inválida.") }
        case ("POST", "/pipelines/run"):
            var budget: Double?
            if let header = request.headers["x-max-budget-ms"] {
                guard let parsed = Double(header), parsed.isFinite, parsed >= 0 else {
                    return .failure(400, code: "invalid_budget", message: "X-Max-Budget-MS deve ser finito e não negativo.")
                }
                budget = parsed
            }
            var id = UUID()
            var waitMS: UInt32?
            var usesDynamic = false
            if let header = request.headers["x-wasm-wait-ms"] {
                guard let ms = UInt32(header), (1...MetadataWasmRuntime.maximumWaitMS).contains(ms) else {
                    return .failure(400, code: "invalid_wait", message: "X-Wasm-Wait-MS deve estar entre 1 e 10000.")
                }
                waitMS = ms
            }
            do {
                // JSON/base64 and multipart parsing stay off the network/main queues.
                let modules = await worker.moduleRegistry.list()
                let dynamic = Set(modules.filter { $0.source == "dynamic" && $0.kind != .ui }.compactMap(\.entryStep))
                let models = await worker.modelSelectionKinds()
                let parsing = Task.detached(priority: .utility) {
                    try Task.checkCancellation()
                    let input = try PipelineInput.parse(request, dynamicSteps: dynamic, dynamicModels: models)
                    try Task.checkCancellation()
                    return input
                }
                let input = try await withTaskCancellationHandler {
                    try await parsing.value
                } onCancel: { parsing.cancel() }
                id = input.jobID
                usesDynamic = !input.selection.wasmSteps.isEmpty
                try Task.checkCancellation()
                let result = try await worker.run(imageData: input.data, maxBudgetMS: budget, id: id,
                    waitMS: waitMS, contentType: input.contentType, selection: input.selection)
                try Task.checkCancellation() // skip JSON/base64 response serialization after disconnect
                return .json(result)
            } catch let error as InferenceError {
                return .failure(error.status, code: error.code, message: error.message, retryAfter: error.status == 503 ? 2 : nil)
            } catch JobControlError.duplicateID {
                return .failure(409, code: "duplicate_job_id", message: "Já existe um job com esse ID.")
            } catch JobControlError.cancelled(let id) {
                return .json(JobStatus(jobID: id, state: .cancelled), status: 409)
            } catch is CancellationError {
                return .json(JobStatus(jobID: id, state: .cancelled), status: 409)
            } catch let rejection as WorkerRejection {
                return .failure(
                    503, code: usesDynamic && rejection.code == "conserving" ? "conserving_resources" : rejection.code,
                    message: rejection.message, retryAfter: rejection.retryAfter
                )
            } catch WasmStepError.rejected {
                return .failure(422, code: "wasm_rejected", message: "O módulo de validação recusou os metadados.")
            } catch PipelineError.invalidImage {
                return .failure(422, code: "invalid_image", message: "ImageIO não reconheceu metadados válidos.")
            } catch {
                return .failure(500, code: "pipeline_failed", message: "Falha ao executar o pipeline.")
            }
        case (_, "/health"), (_, "/pipelines/jobs"), (_, "/pipelines/run"), (_, "/pipelines/estimate"):
            var response = HTTPResponse.failure(405, code: "method_not_allowed", message: "Método não permitido.")
            response.headers["Allow"] = request.path == "/health" || request.path == "/pipelines/jobs" ? "GET" : "POST"
            return response
        default:
            let segments = request.path.split(separator: "/")
            if segments.count == 3, segments[0] == "pipelines", segments[1] == "jobs",
               let id = UUID(uuidString: String(segments[2])) {
                let status: JobStatus?
                switch request.method {
                case "GET": status = await worker.status(id: id)
                case "DELETE": status = await worker.cancel(id: id)
                default:
                    var response = HTTPResponse.failure(405, code: "method_not_allowed", message: "Método não permitido.")
                    response.headers["Allow"] = "GET, DELETE"
                    return response
                }
                guard let status else {
                    return .failure(404, code: "job_not_found", message: "Job não encontrado.")
                }
                return .json(status, status: status.state == .cancelling ? 202 : 200)
            }
            return .failure(404, code: "not_found", message: "Rota inexistente.")
        }
    }
    private static func modelRoute(_ request: HTTPRequest, worker: WorkerService) async -> HTTPResponse? {
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[1] == "models" else { return nil }
        if parts.count == 2 {
            guard request.method == "GET" else { return .failure(405, code: "method_not_allowed", message: "Use GET.") }
            struct Listing: Encodable { let models: [DynamicModelSummary] }
            return .json(Listing(models: await worker.modelList()))
        }
        guard parts.count == 3 || (parts.count == 4 && parts[3] == "rollback") else {
            return .failure(404, code: "not_found", message: "Rota inexistente.")
        }
        let role = String(parts[2])
        guard DynamicModelRegistry.validRole(role) else { return .failure(400, code: "invalid_model_role", message: "Role inválida.") }
        do {
            if parts.count == 4 {
                guard request.method == "POST" else { return .failure(405, code: "method_not_allowed", message: "Use POST.") }
                return .json(try await worker.rollbackModel(role: role))
            }
            switch request.method {
            case "PUT":
                guard let raw = request.headers["content-length"], !raw.isEmpty,
                      raw.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int(raw), length == request.body.count,
                      length <= HTTPRequestParser.maximumBodyBytes,
                      let header = request.headers["x-model-metadata"], let json = header.data(using: .utf8),
                      let metadata = try? JSONDecoder().decode(DynamicModelMetadata.self, from: json) else {
                    return .failure(400, code: "invalid_model_upload", message: "Informe Content-Length e X-Model-Metadata JSON válidos.")
                }
                return .json(try await worker.installModel(role: role, metadata: metadata, data: request.body))
            case "DELETE":
                try await worker.removeModel(role: role)
                struct Removed: Encodable { let role: String; let removed = true }
                return .json(Removed(role: role))
            default: return .failure(405, code: "method_not_allowed", message: "Use PUT ou DELETE.")
            }
        } catch let error as DynamicModelRegistryError {
            switch error {
            case .notFound: return .failure(404, code: "model_not_found", message: "Modelo ou versão anterior não encontrado.")
            case .busy: return .failure(503, code: "model_install_busy", message: "Outra operação de modelos está em andamento.", retryAfter: 2)
            case .invalidRole: return .failure(400, code: "invalid_model_role", message: "Role inválida ou divergente.")
            case .invalidMetadata: return .failure(400, code: "invalid_model_metadata", message: "Metadados inválidos.")
            case .hashMismatch: return .failure(400, code: "sha256_mismatch", message: "SHA-256 divergente.")
            case .invalidArchive: return .failure(400, code: "invalid_model_archive", message: "ZIP ou pacote inválido.")
            }
        } catch let rejection as WorkerRejection {
            return .failure(503, code: rejection.code, message: rejection.message, retryAfter: rejection.retryAfter)
        } catch {
            return .failure(500, code: "model_install_failed", message: "Falha ao compilar ou armazenar o modelo.")
        }
    }
    private static func moduleRoute(_ request: HTTPRequest, registry: WasmModuleRegistry) async -> HTTPResponse? {
        func invalid(_ code: String, _ message: String) -> HTTPResponse {
            struct Body: Encodable { let error: APIError.Detail; let code: String }
            return .json(Body(error: .init(code: code, message: message), code: code), status: 400)
        }
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[1] == "modules" else { return nil }
        if parts.count == 2 {
            guard request.method == "GET" else {
                var response = HTTPResponse.failure(405, code: "method_not_allowed", message: "Método não permitido.")
                response.headers["Allow"] = "GET"
                return response
            }
            struct Listing: Encodable { let modules: [WasmModuleSummary] }
            return .json(Listing(modules: await registry.list()))
        }
        guard parts.count == 3 || (parts.count == 4 && parts[3] == "rollback") else {
            return .failure(404, code: "not_found", message: "Rota inexistente.")
        }
        let id = String(parts[2])
        guard WasmModuleRegistry.validID(id) else {
            return invalid("invalid_module_id", "ID de módulo inválido.")
        }
        do {
            if parts.count == 4 {
                guard request.method == "POST" else { return .failure(405, code: "method_not_allowed", message: "Use POST.") }
                return .json(try await registry.rollback(id: id))
            }
            switch request.method {
            case "PUT":
                guard let length = request.headers["content-length"],
                      !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }),
                      let parsedLength = Int(length), parsedLength == request.body.count,
                      request.body.count <= HTTPRequestParser.maximumBodyBytes,
                      let json = request.headers["x-module-manifest"], let data = json.data(using: .utf8),
                      let manifest = try? JSONDecoder().decode(WasmModuleManifest.self, from: data) else {
                    return invalid("invalid_module_upload", "Informe Content-Length e X-Module-Manifest JSON válidos.")
                }
                return .json(try await registry.install(id: id, manifest: manifest, wasmData: request.body))
            case "DELETE":
                try await registry.remove(id: id)
                struct Removed: Encodable { let id: String; let removed = true }
                return .json(Removed(id: id))
            default:
                var response = HTTPResponse.failure(405, code: "method_not_allowed", message: "Método não permitido.")
                response.headers["Allow"] = "PUT, DELETE"
                return response
            }
        } catch let error as WasmRegistryError {
            switch error {
            case .notFound: return .failure(404, code: "module_not_found", message: "Módulo ou versão anterior não encontrado.")
            case .invalidID: return invalid("invalid_module_id", "ID de módulo inválido ou divergente.")
            case .unsupportedABI: return invalid("unsupported_abi", "ABI de módulo não suportada.")
            case .unsupportedCapability: return invalid("unsupported_capability", "Capability não suportada.")
            case .unsupportedImport: return invalid("unsupported_import", "Import Wasm não suportado pela ABI vision_v1.")
            case .hashMismatch: return invalid("sha256_mismatch", "SHA-256 divergente.")
            case .invalidWasm: return invalid("invalid_wasm", "Binário Wasm inválido.")
            case .invalidManifest: return invalid("invalid_manifest", "Manifesto inválido.")
            case .ambiguousStep: return .failure(409, code: "ambiguous_step", message: "Mais de um módulo expõe o mesmo step.")
            }
        } catch {
            return .failure(500, code: "module_storage_failed", message: "Falha no armazenamento do módulo.")
        }
    }
    private static func cancelRoute(_ request: HTTPRequest, worker: WorkerService) async -> HTTPResponse? {
        let parts = request.path.split(separator: "/")
        let batch = request.path == "/jobs/cancel"
        let single = (parts.count == 3 && parts[0] == "jobs" && parts[2] == "cancel")
            || (parts.count == 2 && parts[0] == "jobs" && !batch)
        guard batch || single else { return nil }
        let allowed = batch || parts.count == 3 ? "POST" : "DELETE"
        guard request.method == allowed else {
            var response = HTTPResponse.failure(405, code: "method_not_allowed", message: "Método não permitido.")
            response.headers["Allow"] = allowed
            return response
        }
        if batch {
            // Bound control-plane parsing and cancel all IDs atomically on the actor.
            struct Batch: Decodable { let job_ids: [UUID] }
            guard request.body.count <= 8192,
                  let body = try? JSONDecoder().decode(Batch.self, from: request.body),
                  (1...64).contains(body.job_ids.count) else {
                return .failure(400, code: "invalid_job_ids", message: "Informe job_ids com 1 a 64 UUIDs (até 8 KiB).")
            }
            struct Results: Encodable { let results: [JobCancellationResult] }
            return .json(Results(results: await worker.cancelResults(ids: body.job_ids)))
        }
        guard let id = UUID(uuidString: String(parts[1])) else {
            return .failure(400, code: "invalid_job_id", message: "job_id deve ser um UUID.")
        }
        let result = await worker.cancelResult(id: id)
        return .json(result, status: result.capacityReleased ? 200 : 202)
    }

}
