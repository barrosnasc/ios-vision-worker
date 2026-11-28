import SwiftUI
import UIKit

@MainActor
final class AppState: ObservableObject {
    @Published private(set) var snapshot: WorkerSnapshot?
    @Published private(set) var localIP = "detectando…"
    @Published private(set) var serverMessage = "Iniciando…"
    @Published private(set) var isWorkerActive = false
    let port: UInt16
    let appVersion: String

    private let worker = WorkerService()
    private var monitorTask: Task<Void, Never>?
    private var foreground = false

    func cancelRunningJob() {
        guard let id = snapshot?.jobs.first(where: { $0.state == .running || $0.state == .cancelling })?.jobID else { return }
        Task { _ = await worker.cancel(id: id) }
    }
    private var originalBrightness: CGFloat?
    private lazy var server = LocalHTTPServer(worker: worker) { [weak self] status in
        Task { @MainActor [weak self] in await self?.handle(status) }
    }

    init() {
        let configured = (Bundle.main.object(forInfoDictionaryKey: "WorkerPort") as? NSNumber)?.intValue ?? 8085
        port = UInt16(exactly: configured).flatMap { $0 == 0 ? nil : $0 } ?? 8085
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        appVersion = "\(version) (\(build))"
    }

    func start() {
        guard !foreground else { return }
        foreground = true
        serverMessage = "Iniciando…"
        server.start(port: port)
        monitorTask = Task { [weak self, worker] in
            while !Task.isCancelled {
                let snapshot = await worker.snapshot()
                let ip = await Task.detached(priority: .utility) { NetworkAddress.localIPv4() }.value
                guard !Task.isCancelled else { return }
                self?.snapshot = snapshot
                self?.localIP = ip
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    func stop() {
        foreground = false
        monitorTask?.cancel()
        monitorTask = nil
        server.stop()
        Task { await worker.setAccepting(false) }
        isWorkerActive = false
        serverMessage = "Pausado"
        restoreDisplay()
    }

    private func handle(_ status: ServerStatus) async {
        switch status {
        case .ready:
            guard foreground else { return }
            await worker.setAccepting(true)
            // Uma ida ao background pode acontecer durante o await.
            guard foreground else { await worker.setAccepting(false); return }
            isWorkerActive = true
            serverMessage = "HTTP ativo"
            if originalBrightness == nil { originalBrightness = UIScreen.main.brightness }
            UIScreen.main.brightness = min(UIScreen.main.brightness, 0.12)
            UIApplication.shared.isIdleTimerDisabled = true
        case .stopped, .failed:
            await worker.setAccepting(false)
            isWorkerActive = false
            if case .failed(let message) = status { serverMessage = "Erro: \(message)" }
            else { serverMessage = "Pausado" }
            restoreDisplay()
        }
    }

    private func restoreDisplay() {
        UIApplication.shared.isIdleTimerDisabled = false
        if let originalBrightness { UIScreen.main.brightness = originalBrightness }
        originalBrightness = nil
    }
}
