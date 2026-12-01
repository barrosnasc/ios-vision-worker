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
    @Published private(set) var isSleepMode = false
    @Published private(set) var uiPage: OLEDPage = .overview
    @Published private(set) var accessPage = 0
    @Published private(set) var hudDiagnostics = HUDDiagnostics()
    @Published var previewEnabled: Bool {
        didSet { preferences.set(previewEnabled, forKey: "previewImagesInRAM"); worker.previews.configure(enabled: previewEnabled) }
    }
    @Published var sleepSpeed: Double {
        didSet { preferences.set(sleepSpeed, forKey: "sleepSpeed") }
    }
    var previews: PreviewBuffer { worker.previews }
    private let preferences: UserDefaults
    private var inactivity = InactivityTimer()
    private var inactivityTask: Task<Void, Never>?
    private var accessCursor = AccessCursor()
    let port: UInt16
    let appVersion: String

    private let worker = WorkerService()
    private let uiRenderer = OLEDUIRenderer()
    private var monitorTask: Task<Void, Never>?
    private var displayGuardTask: Task<Void, Never>?
    private var layoutTask: Task<Void, Never>?
    private var layoutGeneration: UInt64 = 0
    private var foreground = false
    private var sceneIsActive = false
    private var lifecycleGeneration: UInt64 = 0
    private var listenerGeneration: UInt64?
    private let readBrightness: @MainActor () -> CGFloat
    private let writeBrightness: @MainActor (CGFloat) -> Void
    private let setIdleTimerDisabled: @MainActor (Bool) -> Void

    func releaseModels() { Task { await worker.releaseModels() } }

    func cancelRunningJob() {
        guard let id = snapshot?.jobs.first(where: { $0.state == .running || $0.state == .cancelling })?.jobID else { return }
        Task { _ = await worker.cancel(id: id); snapshot = await worker.snapshot(); refreshOLEDLayout() }
    }
    private var originalBrightness: CGFloat?
    private lazy var server = LocalHTTPServer(worker: worker) { [weak self] status in
        Task { @MainActor [weak self] in await self?.handle(status) }
    }

    init(
        preferences: UserDefaults = .standard,
        readBrightness: @escaping @MainActor () -> CGFloat = { UIScreen.main.brightness },
        writeBrightness: @escaping @MainActor (CGFloat) -> Void = { UIScreen.main.brightness = $0 },
        setIdleTimerDisabled: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }
    ) {
        self.preferences = preferences
        previewEnabled = preferences.bool(forKey: "previewImagesInRAM")
        let speed = preferences.double(forKey: "sleepSpeed")
        sleepSpeed = speed.isFinite && (5...80).contains(speed) ? speed : 22
        self.readBrightness = readBrightness
        self.writeBrightness = writeBrightness
        self.setIdleTimerDisabled = setIdleTimerDisabled
        let configured = (Bundle.main.object(forInfoDictionaryKey: "WorkerPort") as? NSNumber)?.intValue ?? 8085
        port = UInt16(exactly: configured).flatMap { $0 == 0 ? nil : $0 } ?? 8085
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        appVersion = "\(version) (\(build))"
        worker.previews.configure(enabled: previewEnabled)
    }

    func start() {
        sceneIsActive = true
        wakeUp()
        inactivityTask?.cancel()
        inactivityTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                if self.sceneIsActive && self.isWorkerActive { self.sleepIfInactive(at: ProcessInfo.processInfo.systemUptime) }
            }
        }
        guard !foreground else {
            // Returning from an inactive scene can keep the same listener alive.
            setIdleTimerDisabled(isWorkerActive && sceneIsActive)
            return
        }
        foreground = true
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        listenerGeneration = generation
        serverMessage = "Iniciando…"
        listenerState = "starting"
        server.start(port: port, generation: generation)
        monitorTask = Task { [weak self, worker] in
            while !Task.isCancelled {
                let snapshot = await worker.snapshot()
                let ip = await Task.detached(priority: .utility) { NetworkAddress.localIPv4() }.value
                guard !Task.isCancelled else { return }
                self?.snapshot = snapshot
                self?.localIP = ip
                if let self {
                    self.accessPage = min(self.accessPage, self.maximumAccessPage)
                    self.refreshOLEDLayout()
                }
                do { try await Task.sleep(for: .milliseconds(snapshot.state == .busy ? 500 : 2000)) } catch { return }
            }
        }
    }

    func stop() async {
        restoreDisplay()
        guard foreground || listenerGeneration != nil else { return }
        foreground = false
        let listenerToStop = listenerGeneration
        listenerGeneration = nil
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        monitorTask?.cancel()
        monitorTask = nil
        layoutTask?.cancel()
        if let listenerToStop { server.stop(generation: listenerToStop) }
        isWorkerActive = false
        listenerState = "stopped"
        oledLayout = nil
        serverMessage = "Pausado"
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
            setIdleTimerDisabled(sceneIsActive)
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

    func enterSleepMode() {
        guard !isSleepMode else { return }
        originalBrightness = readBrightness()
        isSleepMode = true
        limitSleepBrightness()
        refreshOLEDLayout()
        displayGuardTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, self?.isSleepMode == true else { return }
                self?.limitSleepBrightness()
            }
        }
    }

    func sleepIfInactive(at time: TimeInterval) {
        if !isSleepMode && inactivity.expired(at: time) { enterSleepMode() }
    }

    func userInteracted(wake: Bool = true) {
        if isSleepMode && wake { wakeUp() }
        else { inactivity.reset(at: ProcessInfo.processInfo.systemUptime) }
    }

    func memoryWarning() {
        previews.clear()
        objectWillChange.send()
        releaseModels()
    }

    func wakeUp() {
        inactivity.reset(at: ProcessInfo.processInfo.systemUptime)
        displayGuardTask?.cancel()
        displayGuardTask = nil
        isSleepMode = false
        if let originalBrightness { writeBrightness(originalBrightness) }
        originalBrightness = nil
        refreshOLEDLayout()
    }

    // Synchronous so scene transitions/termination restore the display before any await.
    func restoreDisplay() {
        inactivityTask?.cancel()
        inactivityTask = nil
        sceneIsActive = false
        wakeUp()
        setIdleTimerDisabled(false)
    }

    private func limitSleepBrightness() {
        guard isSleepMode else { return }
        writeBrightness(min(readBrightness(), 0.12))
    }

    var visibleAccesses: [JobAccessTrace] { accessCursor.window(snapshot?.recentAccesses ?? []) }

    var maximumAccessPage: Int { max(0, (visibleAccesses.count - 1) / (uiPage == .metadata ? 1 : 4)) }

    var oledInput: OLEDUIInput? {
        snapshot.map {
            OLEDUIInput(snapshot: $0, ipv4: localIP, port: port, listenerState: listenerState,
                        sleepMode: isSleepMode, appVersion: appVersion, serverMessage: serverMessage,
                        page: uiPage, accessPage: accessPage, accessWindow: visibleAccesses, diagnostics: hudDiagnostics)
        }
    }

    func selectPage(_ page: OLEDPage) {
        guard page != uiPage else { return }
        uiPage = page
        accessCursor.followLatest()
        if page == .metadata { accessCursor.pin(snapshot?.recentAccesses ?? []) }
        accessPage = 0
        refreshOLEDLayout()
    }

    func selectAccessPage(_ page: Int) {
        let selected = min(max(0, page), maximumAccessPage)
        guard selected != accessPage else { return }
        if selected > 0 && accessCursor.ids == nil { accessCursor.pin(snapshot?.recentAccesses ?? []) }
        if selected == 0 && uiPage == .accesses { accessCursor.followLatest() }
        accessPage = selected
        refreshOLEDLayout()
    }

    private func refreshOLEDLayout() {
        // Show the current native snapshot while the next Wasm layout is pending.
        oledLayout = nil
        layoutGeneration &+= 1
        // Coalesce rapid page/snapshot changes into the latest input. Keep at most
        // one renderer call alive, even if a trusted module takes unusually long.
        guard layoutTask == nil, oledInput != nil else { return }
        layoutTask = Task { [weak self, uiRenderer] in
            defer { self?.layoutTask = nil }
            while !Task.isCancelled {
                guard let input = self?.oledInput, let generation = self?.layoutGeneration else { return }
                // File I/O and JSON/Wasm work run on the renderer's actor.
                let rendered = await uiRenderer.renderDetailed(input)
                guard !Task.isCancelled, let self else { return }
                guard self.layoutGeneration == generation else { continue }
                self.oledLayout = rendered.layout
                self.hudDiagnostics = rendered.diagnostics
                return
            }
        }
    }
}
