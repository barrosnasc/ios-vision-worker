import Foundation

enum PipelineRouter {
    static func route(_ request: HTTPRequest, worker: WorkerService) async -> HTTPResponse {
        switch (request.method, request.path) {
        case ("GET", "/health"):
            return .json(await worker.snapshot())
        case ("POST", "/pipelines/estimate"):
            struct Input: Decodable { let input_bytes: Int }
            guard let input = try? JSONDecoder().decode(Input.self, from: request.body),
                  (1...HTTPRequestParser.maximumBodyBytes).contains(input.input_bytes) else {
                return .failure(400, code: "invalid_input_bytes", message: "Informe input_bytes entre 1 e 12 MiB.")
            }
            return .json(await worker.estimate(inputBytes: input.input_bytes))
        case ("POST", "/pipelines/run"):
            let contentType = request.headers["content-type"]?.lowercased() ?? ""
            guard contentType.hasPrefix("image/") || contentType == "application/octet-stream" else {
                return .failure(415, code: "unsupported_media_type", message: "Envie bytes de imagem com Content-Type: image/*.")
            }
            guard !request.body.isEmpty else {
                return .failure(400, code: "empty_image", message: "Envie uma imagem no corpo.")
            }
            var budget: Double?
            if let header = request.headers["x-max-budget-ms"] {
                guard let parsed = Double(header), parsed.isFinite, parsed >= 0 else {
                    return .failure(400, code: "invalid_budget", message: "X-Max-Budget-MS deve ser finito e não negativo.")
                }
                budget = parsed
            }
            do {
                return .json(try await worker.run(imageData: request.body, maxBudgetMS: budget))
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
        case (_, "/health"), (_, "/pipelines/run"), (_, "/pipelines/estimate"):
            var response = HTTPResponse.failure(405, code: "method_not_allowed", message: "Método não permitido.")
            response.headers["Allow"] = request.path == "/health" ? "GET" : "POST"
            return response
        default:
            return .failure(404, code: "not_found", message: "Rota inexistente.")
        }
    }
}
