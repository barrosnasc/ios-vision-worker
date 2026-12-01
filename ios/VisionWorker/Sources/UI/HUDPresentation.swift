import Foundation

/// Presentation-only formatting. Values remain measured; unknown is never zero.
enum HUDPresentation {
    static func time(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        return value >= 1000 ? String(format: "%.2f s", value / 1000) : String(format: "%.1f ms", value)
    }
    static func bytes(_ value: Int) -> String {
        value >= 1_048_576 ? String(format: "%.1f MiB", Double(value) / 1_048_576) : String(format: "%.0f KiB", Double(value) / 1024)
    }
    static func profile(_ access: OLEDUIInput.Access) -> String {
        access.profile ?? access.request.map { $0.steps.isEmpty ? "metadata" : $0.steps.joined(separator: "+") } ?? "—"
    }
    static func result(_ state: String) -> String {
        switch state { case "completed": "concluído"; case "failed": "falhou"; case "cancelled": "cancelado"; case "cancelling": "cancelando"; case "queued": "aguardando"; case "running": "executando"; default: state }
    }
    static func cache(_ events: [SlotAccess]?) -> String {
        guard let events, !events.isEmpty else { return "—" }
        return events.map { event in
            let text = event.disposition == .reused ? "reutilizado" : (event.disposition == .switched ? "trocado" : "carregado")
            return "\(event.model): \(text)"
        }.joined(separator: " · ")
    }
    static func availability(_ input: OLEDUIInput) -> String {
        if input.listenerState != "ready" { return input.listenerState == "starting" ? "INICIANDO" : "INDISPONÍVEL" }
        switch input.state { case "conserving": return "CONSERVANDO"; case "busy": return input.activeJob?.state == "cancelling" ? "CANCELANDO" : "OCUPADO"; default: return "PRONTO" }
    }
    static func success(_ input: OLEDUIInput) -> String {
        let count = input.completedJobs + input.failedJobs
        guard count > 0 else { return "— / 0 finalizados" }
        return String(format: "%.0f%% · %d/%d finalizados", Double(input.completedJobs) / Double(count) * 100, input.completedJobs, count)
    }
    static func latencyRange(_ input: OLEDUIInput) -> String {
        let values = input.usageSeries.compactMap(\.latencyMS)
        guard let low = values.min(), let high = values.max() else { return "sem conclusões" }
        return "\(time(low)) – \(time(high))"
    }
    static func window(_ input: OLEDUIInput) -> String {
        guard let last = input.usageSeries.last else { return "sem amostras" }
        let start = input.usageSeries.first?.intervalStartS ?? input.usageSeries.first?.elapsedS ?? last.elapsedS
        return String(format: "%.0f s · %d intervalos", max(0, last.elapsedS - start), input.usageSeries.count)
    }
    static func layout(_ input: OLEDUIInput) -> OLEDLayout {
        func row(_ label: String, _ value: String, _ tone: OLEDRowTone = .normal) -> OLEDRow { OLEDRow(label: label, value: value, tone: tone) }
        func group(_ title: String, _ rows: [OLEDRow]) -> OLEDSection { OLEDSection(title: title, rows: rows) }
        var sections: [OLEDSection] = []
        switch input.uiPage {
        case "queue":
            for job in input.jobs {
                sections.append(group("#\(job.queueOrder) · \(job.jobID)", [
                    row(job.request?.steps.joined(separator: "+").nonempty ?? "metadata", result(job.state)),
                    row("Espera na fila", time(job.queueWaitMS), .muted)
                ]))
            }
            if sections.isEmpty { sections = [group("Fila", [row("Jobs", "nenhum aguardando")])] }
        case "accesses":
            for access in input.recentAccesses.reversed().dropFirst(input.accessPage * 4).prefix(4) {
                sections.append(group(profile(access), [
                    row(result(access.state), time(access.durationMS), access.state == "failed" ? .warning : .accent),
                    row("\(access.width.map(String.init) ?? "—") × \(access.height.map(String.init) ?? "—") · \(bytes(access.inputBytes))",
                        access.state == "failed" ? access.result : String(access.jobID.prefix(8)), .muted)
                ]))
            }
            if sections.isEmpty { sections = [group("Acessos", [row("Histórico", "nenhuma requisição")])] }
        case "metadata":
            if let access = input.recentAccesses.reversed().dropFirst(input.accessPage).first {
                sections = [
                    group("Pedido / \(profile(access))", [row("Job", access.jobID), row("Resultado", "\(result(access.state)) · \(access.result)", access.state == "failed" ? .warning : .normal)]),
                    group("Execução", [row("Tentados", access.executedModels.joined(separator: "+").nonempty ?? "nenhum"), row("Cache", cache(access.cacheEvents))]),
                    group("Tempos medidos", [row("Total / fila", "\(time(access.durationMS)) / \(time(access.queueWaitMS))"), row("Preparo / carga / infer.", "\(time(access.decodeMS)) / \(time(access.loadMS)) / \(time(access.inferMS))")]),
                    group("Imagem / análise", [row("\(access.image?.format ?? "—") · \(bytes(access.inputBytes))", "\(access.width.map(String.init) ?? "—") × \(access.height.map(String.init) ?? "—")"), row(access.thumbnailBytes == nil ? (access.analysis?.flags.joined(separator: "+").nonempty ?? "sem flags") : "Thumbnail JXL", access.thumbnailBytes.map { "\(bytes($0)) · \(time(access.thumbnailMS))" } ?? (access.wasmModules.joined(separator: "+").nonempty ?? "sem Wasm"), .muted)])
                ]
            } else { sections = [group("Dados", [row("Histórico", "nenhuma requisição")])] }
        case "usage":
            sections = [
                group("Latência total / inclui fila", [row(input.latestAccess.map { "Último · \(profile($0)) · \(result($0.state))" } ?? "Último", time(input.latestAccess?.durationMS)), row("Média geral · \(input.latencySamples) amostras", time(input.avgMS))]),
                group("Estimativa / \(input.estimateProfile ?? "sem perfil")", [row("EMA · \(input.confidence ?? "sem amostras")", time(input.estimatedMS))]),
                group("Tempo ocupado / 0–100%", [row("Ocupação", TelemetrySparkline.render(input.usageSeries.map { $0.usagePercent }, ceiling: 100), .accent), row("Último intervalo", input.usageSeries.last.map { String(format: "%.1f%%", $0.usagePercent) } ?? "—", .muted)]),
                group("Latência / escala automática", [row("Latência", TelemetrySparkline.render(input.usageSeries.map(\.latencyMS)), .accent), row("Mín / máx", latencyRange(input)), row("Janela · \(window(input))", "· sem conclusão; teste ocupa FIFO", .muted)])
            ]
        case "network":
            sections = [
                group("Conexão", [row("Endpoint", input.endpoint), row("Servidor", input.serverMessage)]),
                group("Apresentação", [row("App", input.appVersion), row("HUD / origem", input.hudSource), row("SHA-256", String(input.hudHash.prefix(16))), row("Estado HUD", input.hudReason.nonempty ?? "Wasm HUD 2 / ativo")]),
                group("Configuração", [row("IP / porta", "automático / Info.plist", .muted), row("Interface", input.interface, .muted)])
            ]
        default:
            let last = input.latestAccess
            sections = [
                group("Último resultado", [row(last.map(profile) ?? "sem requisições", last.map { "\(result($0.state)) · \(time($0.durationMS))" } ?? "—", last?.state == "failed" ? .warning : .accent), row("Cache", cache(last?.cacheEvents), .muted)]),
                group("Recursos", [row("Térmico", input.thermalState, input.thermalState == "nominal" ? .normal : .warning), row("Disponível ao processo", String(format: "%.0f MiB", input.availableMemoryMB))]),
                group("Sessão / admitidos", [row("Sucesso", success(input)), row("Falhas / cancelados", "\(input.failedJobs) / \(input.cancelledJobs)"), row("Recusas / JXL gerados", "\(input.rejectedJobs) / \(input.thumbnailsGenerated)", .muted)]),
                group("Estimativa / \(input.estimateProfile ?? "sem perfil")", [row(input.confidence ?? "sem amostras", time(input.estimatedMS))])
            ]
        }
        return OLEDLayout(title: OLEDPage(rawValue: input.uiPage)?.title ?? "Resumo", sections: sections)
    }
}

private extension String {
    var nonempty: String? { isEmpty ? nil : self }
}

/// Freeze IDs while browsing; new completions never change the selected record.
struct AccessCursor {
    private(set) var ids: [String]? = nil
    mutating func pin(_ traces: [JobAccessTrace]) { ids = traces.suffix(8).map(\.jobID) }
    mutating func followLatest() { ids = nil }
    func window(_ traces: [JobAccessTrace]) -> [JobAccessTrace] {
        guard let ids else { return Array(traces.suffix(8)) }
        let lookup = Dictionary(traces.map { ($0.jobID, $0) }, uniquingKeysWith: { _, last in last })
        return ids.compactMap { lookup[$0] }
    }
}

/// Keep a rendered page stable while its replacement is being computed.
struct HUDLayoutStore {
    private(set) var page: OLEDPage?
    private(set) var layout: OLEDLayout?
    private var selection: String?
    mutating func begin(page: OLEDPage, selection: String? = nil) {
        if self.page != page || self.selection != selection {
            layout = nil; self.page = page; self.selection = selection
        }
    }
    mutating func accept(_ layout: OLEDLayout?, page: OLEDPage) {
        guard self.page == page else { return }
        self.layout = layout
    }
}
