import Foundation
import Network

enum ServerStatus: Sendable {
    case ready(UInt64), stopped(UInt64), failed(String, UInt64)
}

/// Estado mutável acessado somente em `queue`; callbacks externos são Sendable.
final class LocalHTTPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "br.com.visionworker.http", qos: .utility)
    private let worker: WorkerService
    private let onStatus: @Sendable (ServerStatus) -> Void
    private var listener: NWListener?
    private var listenerGeneration: UInt64?
    private var connections: [UUID: HTTPConnection] = [:]
    private var enabled = false
    private let maximumConnections = 12

    init(worker: WorkerService, onStatus: @escaping @Sendable (ServerStatus) -> Void) {
        self.worker = worker
        self.onStatus = onStatus
    }

    func start(port: UInt16, generation: UInt64) {
        queue.async { [self] in
            guard !enabled else {
                if listenerGeneration == generation { onStatus(.ready(generation)) }
                return
            }
            enabled = true
            listenerGeneration = generation
            do {
                guard let endpointPort = NWEndpoint.Port(rawValue: port), port != 0 else {
                    throw HTTPFailure(status: 500, code: "invalid_port", message: "Porta inválida.")
                }
                let tcp = NWProtocolTCP.Options()
                tcp.noDelay = true
                let parameters = NWParameters(tls: nil, tcp: tcp)
                let newListener = try NWListener(using: parameters, on: endpointPort)
                // Bonjour também permite a descoberta e a autorização de rede local.
                newListener.service = NWListener.Service(name: "VisionWorker", type: "_visionworker._tcp")
                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    guard let self, let newListener, self.listener === newListener,
                          self.listenerGeneration == generation else { return }
                    switch state {
                    case .ready: self.onStatus(.ready(generation))
                    case .failed(let error):
                        self.stopOnQueue()
                        self.onStatus(.failed(error.localizedDescription, generation))
                    default: break
                    }
                }
                newListener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection)
                }
                listener = newListener
                newListener.start(queue: queue)
            } catch {
                enabled = false
                listenerGeneration = nil
                onStatus(.failed(error.localizedDescription, generation))
            }
        }
    }

    func stop(generation: UInt64) {
        queue.async { [self] in
            guard listenerGeneration == generation else { return }
            stopOnQueue()
            onStatus(.stopped(generation))
        }
    }

    private func stopOnQueue() {
        enabled = false
        listenerGeneration = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        let oldConnections = Array(connections.values)
        connections.removeAll()
        for connection in oldConnections { connection.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        guard enabled else { connection.cancel(); return }
        let id = UUID()
        let overloaded = connections.count >= maximumConnections
        let session = HTTPConnection(
            connection: connection, queue: queue, worker: worker,
            onClose: { [weak self] in self?.connections.removeValue(forKey: id) }
        )
        if overloaded {
            // Não reter conexões excedentes; a resposta e seu timeout retêm a sessão.
            session.start(rejection: .failure(
                503, code: "connection_limit", message: "Muitas conexões simultâneas.", retryAfter: 5
            ))
        } else {
            connections[id] = session
            session.start()
        }
    }
}

/// NWConnection e seus callbacks usam a mesma fila serial do servidor.
final class HTTPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let worker: WorkerService
    private let onClose: @Sendable () -> Void
    private var parser = HTTPRequestParser()
    private var timeout: DispatchWorkItem?
    private var requestTask: Task<Void, Never>?
    private var finished = false
    private var responded = false
    private var sentContinue = false
    private var webSocket: WebSocketConnection?

    init(
        connection: NWConnection, queue: DispatchQueue, worker: WorkerService,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.worker = worker
        self.onClose = onClose
    }

    func start(rejection: HTTPResponse? = nil) {
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.cancel() }
            if case .cancelled = state { self?.cancel() }
        }
        connection.start(queue: queue)
        armTimeout(seconds: 15)
        if let rejection { send(rejection) } else { receive() }
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        timeout?.cancel()
        timeout = nil
        requestTask?.cancel()
        requestTask = nil
        webSocket?.cancel(); webSocket = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose()
    }

    private func armTimeout(seconds: Double) {
        timeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.responded { self.cancel() }
            else {
                self.requestTask?.cancel()
                self.send(.failure(408, code: "request_timeout", message: "Tempo da requisição esgotado."))
            }
        }
        timeout = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) {
            [weak self] data, _, complete, error in
            guard let self, !self.finished, !self.responded else { return }
            do {
                if let request = try self.parser.append(data ?? Data()) {
                    if request.path == "/ws/stream" {
                        self.upgrade(request)
                        return
                    }
                    // Compiling a Core ML package may take longer than an image job.
                    let modelUpload = request.method == "PUT" && request.path.split(separator: "/").first == "models"
                    self.armTimeout(seconds: modelUpload ? 600 : 60)
                    self.requestTask = Task { [weak self, worker = self.worker] in
                        let response = await PipelineRouter.route(request, worker: worker)
                        guard !Task.isCancelled, let self else { return }
                        self.queue.async { self.send(response) }
                    }
                    self.watchDisconnect()
                } else if error != nil || complete {
                    self.send(.failure(400, code: "incomplete_request", message: "Corpo incompleto."))
                } else {
                    if self.parser.expectsContinue, !self.sentContinue {
                        self.sentContinue = true
                        self.connection.send(
                            content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                            completion: .contentProcessed { _ in }
                        )
                    }
                    self.receive()
                }
            } catch let failure as HTTPFailure {
                self.send(.failure(failure.status, code: failure.code, message: failure.message))
            } catch {
                self.send(.failure(400, code: "invalid_request", message: "Requisição inválida."))
            }
        }
    }

    private func upgrade(_ request: HTTPRequest) {
        do {
            let handshake = try WebSocketCodec.upgrade(request)
            responded = true
            armTimeout(seconds: 5)
            let stream = WebSocketConnection(connection: connection, worker: worker) { [weak self] in
                guard let self else { return }
                self.queue.async { self.cancel() }
            }
            webSocket = stream
            let remainder = parser.takeUpgradeRemainder()
            connection.send(content: handshake, completion: .contentProcessed { [weak self] error in
                guard let self, !self.finished else { return }
                if error != nil { self.cancel(); return }
                self.timeout?.cancel(); self.timeout = nil
                stream.start(remainder: remainder)
            })
        } catch {
            send(.failure(400, code: "invalid_websocket_upgrade", message: "Upgrade WebSocket v13 inválido."))
        }
    }

    private func watchDisconnect() {
        // A pending receive is required to observe FIN/RST while a pipeline is
        // running. This protocol supports one request per connection, no
        // pipelining or write-half-close while waiting for the response.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] data, _, complete, error in
            guard let self, !self.finished else { return }
            if complete || error != nil || !(data?.isEmpty ?? true) { self.cancel() }
            else { self.watchDisconnect() }
        }
    }

    private func send(_ response: HTTPResponse) {
        guard !finished, !responded else { return }
        responded = true
        armTimeout(seconds: 5)
        // Retenção até completar envio inclusive nas respostas de sobrecarga.
        connection.send(content: response.wireData, completion: .contentProcessed { [self] _ in cancel() })
    }
}
