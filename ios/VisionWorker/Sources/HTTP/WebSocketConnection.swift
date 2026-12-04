import Foundation
import Network

/// Dedicated utility queue for framing; server queue only hands off byte chunks.
final class WebSocketConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "br.com.visionworker.websocket", qos: .utility)
    private let onClose: @Sendable () -> Void
    private var codec = WebSocketCodec()
    private var session: StreamSession?
    private var closed = false
    private var closing = false
    private var heartbeat: DispatchSourceTimer?
    private var awaitingPong = false
    private var queuedOutputBytes = 0
    private var inputTask: Task<Void, Never>?
    private let worker: WorkerService

    init(connection: NWConnection, worker: WorkerService, onClose: @escaping @Sendable () -> Void) {
        self.connection = connection; self.worker = worker; self.onClose = onClose
    }
    func start(remainder: Data) {
        queue.async { [self] in
            guard !closed else { return }
            session = StreamSession(worker: worker) { [weak self] data in
                guard let self else { return }
                self.queue.async { self.send(opcode: 1, payload: data) }
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 15, repeating: 15)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if self.awaitingPong { self.close(); return }
                self.awaitingPong = true
                self.send(opcode: 9, payload: Data("visionworker".utf8))
            }
            heartbeat = timer; timer.resume()
            consume(remainder)
        }
    }
    func cancel() { queue.async { self.close() } }
    private func close() {
        guard !closed else { return }
        closed = true; heartbeat?.cancel(); heartbeat = nil
        inputTask?.cancel(); inputTask = nil
        if let session { Task { await session.disconnect() } }
        session = nil; codec = WebSocketCodec()
        connection.cancel(); onClose()
    }
    private func send(opcode: UInt8, payload: Data) {
        guard !closed, !closing else { return }
        let bytes = WebSocketCodec.encode(opcode: opcode, payload: payload)
        // A peer that does not read may not retain unbounded results in Network.
        guard queuedOutputBytes + bytes.count <= 1_048_576 else { close(); return }
        queuedOutputBytes += bytes.count
        connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queue.async {
                self.queuedOutputBytes -= bytes.count
                if error != nil { self.close() }
            }
        })
    }
    private func receive() {
        guard !closed, !closing else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                if complete || error != nil { self.close(); return }
                self.consume(data ?? Data())
            }
        }
    }
    private func consume(_ bytes: Data) {
        do { try codec.append(bytes); processNext() }
        catch { protocolClose() }
    }
    private func processNext() {
        guard !closed, !closing else { return }
        do {
            while let message = try codec.next() {
                switch message.opcode {
                case 8:
                    beginClose(payload: message.payload)
                    return
                case 9: send(opcode: 10, payload: message.payload)
                case 10:
                    if message.payload == Data("visionworker".utf8) { awaitingPong = false }
                default:
                    guard let session else { close(); return }
                    // One ingress task at a time preserves wire order and bounds memory.
                    inputTask = Task { [weak self] in
                        await session.receive(opcode: message.opcode, payload: message.payload)
                        guard let self else { return }
                        self.queue.async { self.inputTask = nil; self.processNext() }
                    }
                    return
                }
            }
            receive()
        } catch { protocolClose() }
    }
    private func protocolClose() { beginClose(payload: Data([0x03, 0xEA])) } // 1002
    private func beginClose(payload: Data) {
        guard !closed, !closing else { return }
        closing = true
        inputTask?.cancel(); inputTask = nil
        if let session { Task { await session.disconnect() } }
        session = nil
        codec = WebSocketCodec(); heartbeat?.cancel(); heartbeat = nil
        let bytes = WebSocketCodec.encode(opcode: 8, payload: payload)
        connection.send(content: bytes, completion: .contentProcessed { [weak self] _ in self?.cancel() })
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.close() }
    }
}
