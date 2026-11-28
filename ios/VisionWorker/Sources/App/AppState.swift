import SwiftUI
import UIKit

@MainActor
final class AppState: ObservableObject {
    @Published private(set) var snapshot: WorkerSnapshot?
    @Published private(set) var localIP = "detectando…"
    @Published private(set) var serverMessage = "Iniciando…"
    @Published private(set) var isWorkerActive = false
    @Published private(set) var listenerState = "starting"
    @Published private(set) var oledLayout: OLEDLayout?
    let port: UInt16
    let appVersion: String

    private let worker = WorkerService()
    private let uiRenderer = OLEDUIRenderer()
    private var monitorTask: Task<Void, Never>?
    private var displayGuardTask: Task<Void, Never>?
    private var foreground = false
    private var lifecycleGeneration: UInt64 = 0
    private var listenerGeneration: UInt64?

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
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        listenerGeneration = generation
        serverMessage = "Iniciando…"
        listenerState = "starting"
        server.start(port: port, generation: generation)
        displayGuardTask = Task { [weak self] in
            while !Task.isCancelled {
                if self?.isWorkerActive == true {
                    UIScreen.main.brightness = min(UIScreen.main.brightness, 0.12)
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        monitorTask = Task { [weak self, worker, uiRenderer] in
            while !Task.isCancelled {
                let snapshot = await worker.snapshot()
                let ip = await Task.detached(priority: .utility) { NetworkAddress.localIPv4() }.value
                guard !Task.isCancelled else { return }
                self?.snapshot = snapshot
                self?.localIP = ip
                let port = self?.port ?? 8085
                let input = OLEDUIInput(snapshot: snapshot, ipv4: ip, port: port,
                                        listenerState: self?.listenerState ?? "unknown")
                let layout = await Task.detached(priority: .utility) { await uiRenderer.render(input) }.value
                guard !Task.isCancelled else { return }
                self?.oledLayout = layout
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    func stop() async {
        guard foreground || listenerGeneration != nil else { return }
        foreground = false
        let listenerToStop = listenerGeneration
        listenerGeneration = nil
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        monitorTask?.cancel()
        monitorTask = nil
        displayGuardTask?.cancel()
        displayGuardTask = nil
        if let listenerToStop { server.stop(generation: listenerToStop) }
        isWorkerActive = false
        listenerState = "stopped"
        oledLayout = nil
        serverMessage = "Pausado"
        restoreDisplay()
        await worker.setAccepting(false, generation: generation)
    }

    private func handle(_ status: ServerStatus) async {
        switch status {
        case .ready(let generation):
            guard foreground, lifecycleGeneration == generation,
                  listenerGeneration == generation else { return }
            await worker.setAccepting(true, generation: generation)
            // Ignora o callback se background/foreground mudou durante o await.
            guard foreground, lifecycleGeneration == generation,
                  listenerGeneration == generation else { return }
            isWorkerActive = true
            listenerState = "ready"
            serverMessage = "HTTP ativo"
            if originalBrightness == nil { originalBrightness = UIScreen.main.brightness }
            UIScreen.main.brightness = min(UIScreen.main.brightness, 0.12)
            UIApplication.shared.isIdleTimerDisabled = true
        case .stopped(let listener), .failed(_, let listener):
            guard foreground, lifecycleGeneration == listener,
                  listenerGeneration == listener else { return }
            listenerGeneration = nil
            lifecycleGeneration &+= 1
            let generation = lifecycleGeneration
            isWorkerActive = false
            if case .failed(let message, _) = status {
                listenerState = "failed"
                serverMessage = "Erro: \(message)"
            } else {
                listenerState = "stopped"
                serverMessage = "Pausado"
            }
            restoreDisplay()
            await worker.setAccepting(false, generation: generation)
        }
    }

    private func restoreDisplay() {
        UIApplication.shared.isIdleTimerDisabled = false
        if let originalBrightness { UIScreen.main.brightness = originalBrightness }
        originalBrightness = nil
    }
}
