import SwiftUI

struct OLEDStatusView: View {
    @ObservedObject var appState: AppState
    @State private var shiftIndex = 0
    private let shifts: [CGSize] = [
        .zero, CGSize(width: 5, height: 3), CGSize(width: -4, height: 5),
        CGSize(width: -5, height: -3), CGSize(width: 4, height: -5)
    ]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 20) {
                pagePicker
                if appState.uiPage == .accesses || appState.uiPage == .metadata { accessNavigation }
                ScrollView {
                    Group {
                        if let layout = appState.oledLayout { customLayout(layout) }
                        else { nativeLayout }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
                }
                .scrollIndicators(.hidden)
                HStack {
                    if activeJob != nil, appState.oledLayout?.showCancelButton ?? true { cancelButton }
                    Spacer()
                    sleepButton
                }
            }
            .foregroundStyle(Color(white: 0.45))
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: 480)
            .offset(appState.isSleepMode ? shifts[shiftIndex] : .zero)
        }
        .task(id: appState.isSleepMode) {
            shiftIndex = 0
            guard appState.isSleepMode else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard !Task.isCancelled, appState.isSleepMode else { return }
                withAnimation(.easeInOut(duration: 2)) { shiftIndex = (shiftIndex + 1) % shifts.count }
            }
        }
    }

    private var pagePicker: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 4) {
            ForEach(OLEDPage.allCases, id: \.self) { page in
                Button { appState.selectPage(page) } label: {
                    Text(page.title)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(Color(white: appState.uiPage == page ? 0.65 : 0.32))
                        .overlay(alignment: .bottom) {
                            if appState.uiPage == page { Rectangle().fill(Color(white: 0.4)).frame(height: 1) }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(appState.uiPage == page ? .isSelected : [])
            }
        }
        .font(.caption)
    }

    private var accessNavigation: some View {
        HStack {
            Button("Anteriores") { appState.selectAccessPage(appState.accessPage + 1) }
                .disabled(appState.accessPage >= appState.maximumAccessPage)
            Spacer()
            Text("\(appState.accessPage + 1) / \(appState.maximumAccessPage + 1)").monospacedDigit()
            Spacer()
            Button("Recentes") { appState.selectAccessPage(appState.accessPage - 1) }
                .disabled(appState.accessPage == 0)
        }
        .font(.caption)
        .buttonStyle(.plain)
    }

    // Host-owned controls remain outside the scrolling Wasm/native content.
    private var sleepButton: some View {
        Button(appState.isSleepMode ? "Acordar" : "Sleep") {
            if appState.isSleepMode { appState.wakeUp() }
            else { appState.enterSleepMode() }
        }
        .font(.caption)
        .foregroundStyle(Color(white: 0.45))
        .buttonStyle(.plain)
        .padding(.vertical, 8)
        .accessibilityHint(appState.isSleepMode ? "Restaura o brilho anterior" : "Reduz o brilho e ativa o deslocamento OLED")
    }

    private var nativeLayout: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("VISION WORKER / \(appState.uiPage.title.uppercased())").font(.caption).tracking(3)
            Text(appState.snapshot?.state.rawValue ?? "idle")
                .font(.largeTitle.monospaced().weight(.light))
            Divider().overlay(Color.gray.opacity(0.2))
            if let input = appState.oledInput { nativeDetails(input) }
            else { Text(appState.serverMessage).font(.caption) }
        }
    }

    @ViewBuilder
    private func nativeDetails(_ input: OLEDUIInput) -> some View {
        switch appState.uiPage {
        case .overview:
            nativeSection("APP / REDE") {
                line("Versão", input.appVersion)
                line("Endpoint", input.endpoint)
            }
            nativeSection("WORKER / FIFO") {
                line("Modelo", input.activeModel ?? "nenhum")
                line("HTTP", input.listenerState)
                line("Aguardando", String(input.queueDepth))
                line("Job ativo", input.activeJob.map { "\($0.jobID) / \($0.state)" } ?? "nenhum")
            }
            nativeSection(appState.isSleepMode ? "SISTEMA / SLEEP" : "SISTEMA / AWAKE") {
                line("Memória / térmico", String(format: "%.0f MiB / %@", input.availableMemoryMB, input.thermalState))
                line("Concluídos / falhas", "\(input.completedJobs) / \(input.failedJobs)")
                line("EMA / confiança", input.estimatedMS.map { String(format: "%.1f ms / %@", $0, input.confidence ?? "—") } ?? "— / sem amostras")
            }
        case .queue:
            nativeSection("FIFO / \(input.queueDepth) AGUARDANDO") {
                if input.jobs.isEmpty { line("Jobs", "nenhum") }
                ForEach(Array(input.jobs.enumerated()), id: \.offset) { _, job in
                    line("\(job.queueOrder) / \(job.jobID)", job.state)
                    line("Tempo na fila", String(format: "%.1f ms", job.queueWaitMS))
                    if let request = job.request {
                        line("Steps", request.steps.joined(separator: "+"))
                        line("Pedido", "\(request.contentType) / \(request.inputBytes) B / wait \(request.waitMS.map(String.init) ?? "—") ms")
                    }
                }
            }
        case .accesses:
            let accesses = Array(input.recentAccesses.reversed().dropFirst(input.accessPage * 4).prefix(4))
            if accesses.isEmpty { line("Acessos", "nenhuma requisição nesta sessão") }
            ForEach(Array(accesses.enumerated()), id: \.offset) { _, access in
                nativeSection(access.jobID) {
                    line("Arquivo", "\(access.inputBytes) B / \(access.width.map(String.init) ?? "—")x\(access.height.map(String.init) ?? "—")")
                    line("Estado / resultado", "\(access.state) / \(access.result)")
                    line("Duração", String(format: "%.1f ms", access.durationMS))
                    line("Módulos Wasm", access.wasmModules.isEmpty ? "nenhum" : access.wasmModules.joined(separator: " + "))
                    line("Estado Wasm", access.wasmStatus ?? "—")
                }
            }
        case .metadata:
            if let access = input.recentAccesses.reversed().dropFirst(input.accessPage).first {
                nativeSection("JOB / \(access.jobID)") {
                    line("Pedido", access.request?.mode ?? "—")
                    line("Models / steps", "\(access.request?.models.joined(separator: "+") ?? "—") / \(access.request?.steps.joined(separator: "+") ?? "—")")
                    line("Core ML executado", access.executedModels.joined(separator: "+"))
                    line("Tipo / bytes", "\(access.request?.contentType ?? "—") / \(access.inputBytes) B")
                    line("Espera / orçamento", "\(access.request?.waitMS.map(String.init) ?? "—") / \(access.request?.maxBudgetMS.map { String(format: "%.1f", $0) } ?? "—") ms")
                    line("Módulo solicitado", access.request?.analysisModule ?? "—")
                }
                nativeSection("METADADOS / IMAGEIO") {
                    if let image = access.image {
                        line("Formato", image.format)
                        line("Resolução / frames", "\(image.width)x\(image.height) / \(image.frameCount)")
                        line("Orientação / bits / alpha", "\(image.orientation) / \(image.bitDepth.map(String.init) ?? "—") / \(image.hasAlpha.map(String.init) ?? "—")")
                    } else { line("Imagem", "metadados indisponíveis") }
                }
                nativeSection("ANÁLISE / WASM") {
                    if let analysis = access.analysis {
                        line("Exibição / proporção", "\(analysis.displayWidth)x\(analysis.displayHeight) / \(analysis.aspectRatio)")
                        line("Área", String(format: "%.3f MP / %llu pixels", analysis.megapixels, analysis.pixelCount))
                        line("Triagem", analysis.flags.isEmpty ? "nenhuma flag" : analysis.flags.joined(separator: " + "))
                        line("Pixels amostrados", analysis.pixelsSampled ? "sim" : "não; análise de metadados")
                    } else { line("Análise", "indisponível") }
                    line("Executado", access.wasmModules.joined(separator: " + "))
                    line("Resultado", "\(access.state) / \(access.result) / \(String(format: "%.1f ms", access.durationMS))")
                }
            } else { line("Dados", "nenhuma requisição nesta sessão") }
        case .usage:
            nativeSection("LATÊNCIA / SUCESSOS SEM ESPERA DE TESTE") {
                line("Média / amostras", "\(input.avgMS.map { String(format: "%.1f ms", $0) } ?? "—") / \(input.latencySamples)")
                line("EMA", input.estimatedMS.map { String(format: "%.1f ms", $0) } ?? "—")
            }
            nativeSection("OCUPAÇÃO FIFO / 0–100%") {
                Text(TelemetrySparkline.render(input.usageSeries.map { $0.usagePercent }, ceiling: 100)).font(.caption.monospaced())
                line("Uso", "Tempo com pipeline ativo; inclui testes")
            }
            nativeSection("LATÊNCIA POR INTERVALO / ESCALA RELATIVA") {
                Text(TelemetrySparkline.render(input.usageSeries.map(\.latencyMS))).font(.caption.monospaced())
                line("Janela", "Até 30 pontos; intervalo mínimo 2 s; · sem amostra")
                line("Pico", input.usageSeries.compactMap(\.latencyMS).max().map { String(format: "%.1f ms", $0) } ?? "—")
            }
        case .network:
            nativeSection("REDE / HTTP") {
                line("Endpoint", input.endpoint)
                line("IPv4", input.ipv4)
                line("Porta", String(input.port))
                line("Listener", input.listenerState)
                line("Servidor", input.serverMessage)
            }
            nativeSection("CONFIGURAÇÃO") {
                line("Interface", input.interface)
                line("Origem do IP", input.ipConfiguration)
                line("Origem da porta", input.portConfiguration)
            }
        }
    }

    private func nativeSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.caption2).tracking(2).foregroundStyle(Color(white: 0.32))
            content()
        }
    }

    private func customLayout(_ layout: OLEDLayout) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(layout.title ?? "VISION WORKER").font(.caption).tracking(3)
            if let subtitle = layout.subtitle {
                Text(subtitle).font(.largeTitle.monospaced().weight(.light))
            }
            Divider().overlay(Color.gray.opacity(0.2))
            if let sections = layout.sections, !sections.isEmpty {
                ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                    nativeSection(section.title) {
                        ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                            line(row.label, row.value).foregroundStyle(toneColor(row.tone))
                        }
                    }
                }
            } else {
                ForEach(Array(layout.rows.enumerated()), id: \.offset) { _, row in
                    line(row.label, row.value).foregroundStyle(toneColor(row.tone))
                }
            }
        }
    }

    private var activeJob: JobObservation? {
        appState.snapshot?.jobs.first(where: { $0.state == .running || $0.state == .cancelling })
    }

    private var cancelButton: some View {
        Button("Cancelar job") { appState.cancelRunningJob() }
            .font(.caption2)
            .foregroundStyle(Color(white: 0.45))
            .buttonStyle(.plain)
    }

    private func toneColor(_ tone: OLEDRowTone) -> Color {
        switch tone {
        case .normal: Color(white: 0.45)
        case .accent: Color(white: 0.58)
        case .warning: Color(white: 0.52)
        case .muted: Color(white: 0.32)
        }
    }

    private func line(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
            Spacer(minLength: 12)
            Text(value).monospaced().monospacedDigit()
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
    }
}
