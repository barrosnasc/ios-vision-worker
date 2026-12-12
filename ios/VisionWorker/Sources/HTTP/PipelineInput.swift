import Foundation

/// Bounded request envelope. Existing clients keep raw image + query parameters;
/// JSON uses image_base64, multipart uses image (or file) and scalar fields.
struct PipelineInput: Sendable {
    let data: Data
    let contentType: String
    let selection: PipelineSelection
    let jobID: UUID

    static func parse(_ request: HTTPRequest, dynamicSteps: Set<String> = [], dynamicModels: [String: String] = [:]) throws -> Self {
        var fields = request.query
        var image = request.body
        var imageType = request.headers["content-type"] ?? ""
        let mediaType = imageType.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        func add(_ key: String, _ value: String) throws {
            guard fields[key] == nil else { throw invalid("Parâmetro duplicado: \(key).") }
            fields[key] = value
        }
        switch mediaType {
        case "application/json":
            struct Payload: Decodable {
                let image_base64: String
                var models: [String]?
                var steps: [String]?
                var thumb_max_size: Int?
                var thumb_quality: Double?
                var job_id: String?
                var model_role: String?
                var conf_threshold: Double?
                var iou_threshold: Double?
                var class_agnostic: Bool?
                var compute_units: String?
                var fallback_cpu: Bool?
            }
            let payload: Payload
            do { payload = try JSONDecoder().decode(Payload.self, from: request.body) }
            catch { throw invalid("JSON requer image_base64 e steps/models como listas; parâmetros de thumbnail devem ser numéricos.") }
            guard let decoded = Data(base64Encoded: payload.image_base64) else { throw invalid("image_base64 inválido.") }
            image = decoded; imageType = "application/octet-stream"
            if let models = payload.models { try add("models", models.joined(separator: ",")) }
            if let steps = payload.steps { try add("steps", steps.joined(separator: ",")) }
            if let size = payload.thumb_max_size { try add("thumb_max_size", String(size)) }
            if let quality = payload.thumb_quality { try add("thumb_quality", String(quality)) }
            if let role = payload.model_role { try add("model_role", role) }
            if let conf = payload.conf_threshold { try add("conf_threshold", String(conf)) }
            if let iou = payload.iou_threshold { try add("iou_threshold", String(iou)) }
            if let agnostic = payload.class_agnostic { try add("class_agnostic", String(agnostic)) }
            if let compute = payload.compute_units { try add("compute_units", compute) }
            if let fallback = payload.fallback_cpu { try add("fallback_cpu", String(fallback)) }
            if let id = payload.job_id { try add("job_id", id) }
        case "multipart/form-data":
            let parts = try multipart(request.body, contentType: imageType)
            guard let file = parts["image"] ?? parts["file"], !(parts["image"] != nil && parts["file"] != nil) else {
                throw invalid("Multipart requer um único campo image ou file.")
            }
            image = file.data; imageType = file.contentType ?? "application/octet-stream"
            for (name, part) in parts where name != "image" && name != "file" {
                guard ["models", "steps", "thumb_max_size", "thumb_quality", "job_id", "model_role", "conf_threshold", "iou_threshold", "class_agnostic", "compute_units", "fallback_cpu"].contains(name), part.data.count <= 1024,
                      let value = String(data: part.data, encoding: .utf8) else { throw invalid("Campo multipart inválido.") }
                if name == "steps" || name == "models", value.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
                    guard let tokens = try? JSONDecoder().decode([String].self, from: part.data) else { throw invalid("Lista multipart inválida.") }
                    try add(name, tokens.joined(separator: ","))
                } else { try add(name, value) }
            }
        default:
            guard mediaType.hasPrefix("image/") || mediaType == "application/octet-stream" else {
                throw InferenceError(code: "unsupported_media_type", message: "Envie imagem crua, JSON image_base64 ou multipart/form-data.", status: 415)
            }
        }
        guard !image.isEmpty else { throw InferenceError(code: "empty_image", message: "Envie uma imagem no corpo.", status: 400) }
        guard image.count <= HTTPRequestParser.maximumBodyBytes else { throw InferenceError(code: "body_too_large", message: "Limite de imagem: 12 MiB.", status: 413) }
        if let role = fields["model_role"] {
            guard (YOLOMetadata.roles.contains(role) || dynamicModels[role] == "yolo"), fields["models"] == nil else { throw invalid("model_role requer um role YOLO e não pode coexistir com models.") }
            fields["models"] = role
        }
        var selection = try PipelineSelection.parse(models: fields["models"], steps: fields["steps"], dynamicSteps: dynamicSteps, dynamicModels: dynamicModels)
        if let value = fields["conf_threshold"] {
            guard let number = Double(value) else { throw invalid("conf_threshold deve ser numérico.") }
            selection.detectionOptions.confidence = number
        }
        if let value = fields["iou_threshold"] {
            guard let number = Double(value) else { throw invalid("iou_threshold deve ser numérico.") }
            selection.detectionOptions.iou = number
        }
        if let value = fields["compute_units"] {
            guard let compute = DetectionOptions.Compute(rawValue: value) else { throw invalid("compute_units: cpu_only, cpu_gpu, cpu_ne ou all.") }
            selection.detectionOptions.compute = compute
        }
        for key in ["class_agnostic", "fallback_cpu"] {
            if let value = fields[key] {
                guard let boolean = Bool(value) else { throw invalid("\(key) deve ser true/false.") }
                if key == "class_agnostic" { selection.detectionOptions.classAgnostic = boolean }
                else { selection.detectionOptions.fallbackCPU = boolean }
            }
        }
        try selection.detectionOptions.validate()
        if ["conf_threshold", "iou_threshold", "compute_units", "class_agnostic", "fallback_cpu"].contains(where: { fields[$0] != nil }),
           !selection.models.contains(where: { YOLOMetadata.roles.contains($0) || dynamicModels[$0] == "yolo" }) { throw invalid("Parâmetros YOLO requerem modelo YOLO.") }
        var options = ThumbnailOptions()
        if let value = fields["thumb_max_size"] {
            guard let size = Int(value) else { throw invalid("thumb_max_size deve ser inteiro.") }
            options.maxSize = size
        }
        if let value = fields["thumb_quality"] {
            guard let quality = Double(value) else { throw invalid("thumb_quality deve ser numérico.") }
            options.quality = quality
        }
        try options.validate()
        selection.thumbnailOptions = options
        let identifiers = [fields["job_id"], request.headers["x-job-id"]].compactMap { $0 }
        let ids = try identifiers.map { value -> UUID in
            guard let id = UUID(uuidString: value) else {
                throw InferenceError(code: "invalid_job_id", message: "job_id e X-Job-ID devem ser UUIDs.", status: 400)
            }
            return id
        }
        guard Set(ids).count <= 1 else {
            throw InferenceError(code: "invalid_job_id", message: "Identificadores de job conflitantes.", status: 400)
        }
        return Self(data: image, contentType: imageType, selection: selection, jobID: ids.first ?? UUID())
    }

    private struct Part { let data: Data; let contentType: String? }
    private static func multipart(_ data: Data, contentType: String) throws -> [String: Part] {
        let parameters = contentType.split(separator: ";").dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }
        guard let raw = parameters.first(where: { $0.lowercased().hasPrefix("boundary=") }) else { throw invalid("Boundary multipart ausente.") }
        let boundary = String(raw.dropFirst(9)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard !boundary.isEmpty, boundary.utf8.count <= 70, boundary.utf8.allSatisfy({ (32...126).contains($0) }) else { throw invalid("Boundary multipart inválido.") }
        let delimiter = Data(("\r\n--" + boundary).utf8)
        let opening = Data(("--" + boundary + "\r\n").utf8)
        guard data.starts(with: opening) else { throw invalid("Multipart inválido.") }
        var cursor = opening.count
        var parts: [String: Part] = [:]
        while parts.count < 16 {
            guard let head = data.range(of: Data("\r\n\r\n".utf8), in: cursor..<data.count),
                  head.lowerBound - cursor <= 4096,
                  let text = String(data: data[cursor..<head.lowerBound], encoding: .utf8) else { throw invalid("Parte multipart incompleta.") }
            var searchStart = head.upperBound
            var boundaryRange: Range<Data.Index>?
            while let candidate = data.range(of: delimiter, in: searchStart..<data.count) {
                let suffix = data[candidate.upperBound...]
                if suffix.starts(with: Data("--".utf8)) || suffix.starts(with: Data("\r\n".utf8)) {
                    boundaryRange = candidate
                    break
                }
                searchStart = candidate.upperBound
            }
            guard let end = boundaryRange else { throw invalid("Parte multipart incompleta.") }
            var headers: [String: String] = [:]
            for line in text.components(separatedBy: "\r\n") {
                guard let colon = line.firstIndex(of: ":") else { throw invalid("Cabeçalho multipart inválido.") }
                let key = line[..<colon].lowercased()
                guard headers[key] == nil else { throw invalid("Cabeçalho multipart duplicado.") }
                headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard let disposition = headers["content-disposition"], disposition.lowercased().hasPrefix("form-data;"),
                  let nameParameter = disposition.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { $0.hasPrefix("name=\"") && $0.hasSuffix("\"") }) else {
                throw invalid("Content-Disposition multipart inválido.")
            }
            let name = String(nameParameter.dropFirst(6).dropLast())
            guard !name.isEmpty, parts[name] == nil else { throw invalid("Campo multipart duplicado.") }
            parts[name] = Part(data: Data(data[head.upperBound..<end.lowerBound]), contentType: headers["content-type"])
            cursor = end.upperBound
            if data[cursor...].starts(with: Data("--".utf8)) {
                let trailing = Data(data[(cursor + 2)...])
                guard trailing.isEmpty || trailing == Data("\r\n".utf8) else { throw invalid("Dados após fim multipart.") }
                return parts
            }
            guard data[cursor...].starts(with: Data("\r\n".utf8)) else { throw invalid("Separador multipart inválido.") }
            cursor += 2
        }
        throw invalid("Multipart excede dezesseis campos.")
    }

    private static func invalid(_ message: String) -> InferenceError { InferenceError(code: "invalid_payload", message: message, status: 400) }
}
