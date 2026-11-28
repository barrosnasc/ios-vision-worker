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
            VStack(alignment: .leading, spacing: 18) {
                if let layout = appState.oledLayout {
                    customLayout(layout)
                } else {
                    nativeLayout
                }
                sleepButton
            }
            .foregroundStyle(Color(white: 0.45))
            .padding(36)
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

    // Host-owned control: even an older/custom Wasm layout cannot hide the wake action.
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
        VStack(alignment: .leading, spacing: 16) {
            Text("VISION WORKER").font(.caption).tracking(4)
            Text(appState.snapshot?.state.rawValue ?? "idle")
                .font(.largeTitle.monospaced().weight(.light))
            Text(appState.serverMessage).font(.caption)
            Divider().overlay(Color.gray.opacity(0.2))
            line("Versão", appState.appVersion)
            line("IP local", appState.localIP)
            line("Porta", String(appState.port))
            line("Memória livre", String(format: "%.0f MiB", appState.snapshot?.availableMemoryMB ?? 0))
            line("Térmico", appState.snapshot?.thermalState.rawValue ?? "—")
            line("Fila", String(appState.snapshot?.queueDepth ?? 0))
            if let activeJob {
                line("Job", "\(activeJob.state.rawValue) · \(activeJob.jobID.uuidString.prefix(8))")
                cancelButton
            } else {
                line("Job ativo", "nenhum")
            }
            line("Jobs concluídos", String(appState.snapshot?.completedJobs ?? 0))
            line("Jobs com falha", String(appState.snapshot?.failedJobs ?? 0))
            if let estimate = appState.snapshot?.estimatedMS {
                line("Estimativa (último perfil)", String(format: "%.1f ms", estimate))
            }
            Text("Mantenha esta tela aberta na rede local.")
                .font(.caption2).padding(.top, 12)
        }
    }

    private func customLayout(_ layout: OLEDLayout) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(layout.title ?? "VISION WORKER").font(.caption).tracking(4)
            if let subtitle = layout.subtitle {
                Text(subtitle).font(.largeTitle.monospaced().weight(.light))
            }
            Divider().overlay(Color.gray.opacity(0.2))
            if let sections = layout.sections, !sections.isEmpty {
                ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(section.title.uppercased()).font(.caption2).tracking(2)
                            .foregroundStyle(Color(white: 0.32))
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
            if layout.showCancelButton, activeJob != nil { cancelButton }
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
        HStack {
            Text(title)
            Spacer(minLength: 12)
            Text(value).monospaced().monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }
        .font(.caption)
    }
}
