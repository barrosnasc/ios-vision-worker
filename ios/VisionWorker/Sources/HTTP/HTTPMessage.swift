import Foundation

struct HTTPRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
    var query: [String: String] = [:]
}

struct HTTPFailure: Error, Sendable {
    let status: Int
    let code: String
    let message: String
}

struct APIError: Encodable {
    struct Detail: Encodable {
        let code: String
        let message: String
    }
    let error: Detail
    let retryAfter: Int?
}

struct HTTPResponse: Sendable {
    let status: Int
    var headers: [String: String] = [:]
    let body: Data

    static func json<T: Encodable>(_ value: T, status: Int = 200) -> HTTPResponse {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        do {
            return HTTPResponse(status: status, body: try encoder.encode(value))
        } catch {
            return HTTPResponse(status: 500, body: Data("{\"error\":{\"code\":\"encoding_failed\"}}".utf8))
        }
    }

    static func failure(
        _ status: Int, code: String, message: String, retryAfter: Int? = nil
    ) -> HTTPResponse {
        var response = json(
            APIError(error: .init(code: code, message: message), retryAfter: retryAfter), status: status
        )
        if let retryAfter { response.headers["Retry-After"] = String(retryAfter) }
        return response
    }

    var wireData: Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 202: reason = "Accepted"
        case 400: reason = "Bad Request"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 408: reason = "Request Timeout"
        case 409: reason = "Conflict"
        case 411: reason = "Length Required"
        case 413: reason = "Content Too Large"
        case 415: reason = "Unsupported Media Type"
        case 417: reason = "Expectation Failed"
        case 422: reason = "Unprocessable Content"
        case 431: reason = "Request Header Fields Too Large"
        case 501: reason = "Not Implemented"
        case 503: reason = "Service Unavailable"
        default: reason = "Internal Server Error"
        }
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        text += "Content-Type: application/json; charset=utf-8\r\n"
        text += "Content-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
        for key in headers.keys.sorted() { text += "\(key): \(headers[key]!)\r\n" }
        return Data((text + "\r\n").utf8) + body
    }
}

/// HTTP mínimo: uma requisição por conexão; corpos com Content-Length, sem chunked.
struct HTTPRequestParser {
    static let maximumHeaderBytes = 16 * 1_024
    static let maximumBodyBytes = 12 * 1_024 * 1_024
    private var buffer = Data()
    private var head: (method: String, path: String, headers: [String: String], length: Int, query: [String: String])?
    private(set) var expectsContinue = false
    private(set) var upgradeRemainder = Data()

    mutating func takeUpgradeRemainder() -> Data {
        let bytes = upgradeRemainder; upgradeRemainder = Data(); return bytes
    }

    mutating func append(_ bytes: Data) throws -> HTTPRequest? {
        buffer.append(bytes)
        if head == nil {
            guard let boundary = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                guard buffer.count <= Self.maximumHeaderBytes else { throw headerTooLarge() }
                return nil
            }
            guard boundary.upperBound <= Self.maximumHeaderBytes else { throw headerTooLarge() }
            guard let text = String(data: buffer[..<boundary.lowerBound], encoding: .utf8) else {
                throw malformed()
            }
            let lines = text.components(separatedBy: "\r\n")
            let requestLine = lines[0].split(separator: " ", omittingEmptySubsequences: false)
            guard requestLine.count == 3,
                  ["HTTP/1.0", "HTTP/1.1"].contains(String(requestLine[2])),
                  requestLine[1].hasPrefix("/") else { throw malformed() }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else {
                    throw malformed()
                }
                let key = String(line[..<colon]).lowercased()
                // Rejeitar duplicatas também elimina Content-Length ambíguo.
                guard key.utf8.allSatisfy({ Self.isToken($0) }), headers[key] == nil else {
                    throw malformed()
                }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !value.contains("\r"), !value.contains("\n") else { throw malformed() }
                headers[key] = value
            }
            if headers["transfer-encoding"] != nil {
                throw HTTPFailure(status: 501, code: "unsupported_transfer_encoding", message: "Use Content-Length; chunked não é suportado.")
            }
            if let expect = headers["expect"] {
                guard expect.lowercased() == "100-continue" else {
                    throw HTTPFailure(status: 417, code: "unsupported_expectation", message: "Expect não suportado.")
                }
                expectsContinue = true
            }
            let method = String(requestLine[0])
            let target = String(requestLine[1])
            let path = String(requestLine[1].split(separator: "?", maxSplits: 1)[0])
            if path == "/ws/stream", requestLine[2] != "HTTP/1.1" { throw malformed() }
            let segments = path.split(separator: "/")
            let emptyCancel = segments.count == 3 && segments[0] == "jobs" && segments[2] == "cancel"
            let emptyRollback = segments.count == 3 && ["modules", "models"].contains(String(segments[0])) && segments[2] == "rollback"
            let upload = method == "PUT" && segments.count == 2 && (segments[0] == "modules" || segments[0] == "models")
            if (method == "POST" && !emptyCancel && !emptyRollback || upload), headers["content-length"] == nil {
                throw HTTPFailure(status: 411, code: "length_required", message: "Informe Content-Length.")
            }
            let rawLength = headers["content-length"] ?? "0"
            guard !rawLength.isEmpty, rawLength.utf8.allSatisfy({ (48...57).contains($0) }),
                  let length = Int(rawLength) else { throw malformed() }
            guard length <= Self.maximumBodyBytes else {
                throw HTTPFailure(status: 413, code: "body_too_large", message: "Limite de imagem: 12 MiB.")
            }
            guard let components = URLComponents(string: "http://localhost" + target), components.fragment == nil else { throw malformed() }
            var query: [String: String] = [:]
            for item in components.queryItems ?? [] {
                guard query[item.name] == nil else { throw malformed() }
                query[item.name] = item.value ?? ""
            }
            head = (method, path, headers, length, query)
            // Normalizar índices de Data antes de receber novos fragmentos.
            buffer = Data(buffer[boundary.upperBound...])
        }
        guard let head else { return nil }
        if head.method == "GET", head.path == "/ws/stream", head.headers["upgrade"] != nil, head.length == 0 {
            upgradeRemainder = buffer; buffer = Data()
            return HTTPRequest(method: head.method, path: head.path, headers: head.headers, body: Data(), query: head.query)
        }
        guard buffer.count <= head.length else { throw malformed() }
        guard buffer.count == head.length else { return nil }
        return HTTPRequest(method: head.method, path: head.path, headers: head.headers, body: buffer, query: head.query)
    }

    private static func isToken(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || Array("!#$%&'*+-.^_`|~".utf8).contains(byte)
    }

    private func malformed() -> HTTPFailure {
        HTTPFailure(status: 400, code: "invalid_http", message: "Requisição HTTP inválida.")
    }

    private func headerTooLarge() -> HTTPFailure {
        HTTPFailure(status: 431, code: "headers_too_large", message: "Limite de cabeçalhos: 16 KiB.")
    }
}
