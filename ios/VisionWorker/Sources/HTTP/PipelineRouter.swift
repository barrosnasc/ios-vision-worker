import Foundation

enum PipelineRouter {
    static func route(_ request: HTTPRequest, worker: WorkerService) async -> HTTPResponse {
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
                var selection = try PipelineSelection.parse(models: input.models?.joined(separator: ","), steps: input.steps?.joined(separator: ","))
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
            let id: UUID
            if let header = request.headers["x-job-id"] {
                guard let parsed = UUID(uuidString: header) else {
                    return .failure(400, code: "invalid_job_id", message: "X-Job-ID deve ser um UUID.")
                }
                id = parsed
            } else {
                id = UUID()
            }
            var waitMS: UInt32?
            if let header = request.headers["x-wasm-wait-ms"] {
                guard let ms = UInt32(header), (1...MetadataWasmRuntime.maximumWaitMS).contains(ms) else {
                    return .failure(400, code: "invalid_wait", message: "X-Wasm-Wait-MS deve estar entre 1 e 10000.")
                }
                waitMS = ms
            }
            do {
                // JSON/base64 and multipart parsing stay off the network/main queues.
                let input = try await Task.detached(priority: .utility) { try PipelineInput.parse(request) }.value
                return .json(try await worker.run(imageData: input.data, maxBudgetMS: budget, id: id, waitMS: waitMS, contentType: input.contentType, selection: input.selection))
            } catch let error as InferenceError {
                return .failure(error.status, code: error.code, message: error.message, retryAfter: error.status == 503 ? 2 : nil)
            } catch JobControlError.duplicateID {
                return .failure(409, code: "duplicate_job_id", message: "Já existe um job com esse ID.")
            } catch JobControlError.cancelled(let id) {
                return .json(JobStatus(jobID: id, state: .cancelled), status: 409)
            } catch let rejection as WorkerRejection {
                return .failure(
                    503, code: rejection.code, message: rejection.message, retryAfter: rejection.retryAfter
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
}
