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
                let activeJob = appState.snapshot?.jobs.first(where: { $0.state == .running || $0.state == .cancelling })
                if let activeJob {
                    line("Job", "\(activeJob.state.rawValue) · \(activeJob.jobID.uuidString.prefix(8))")
                    Button("Cancelar job") { appState.cancelRunningJob() }
                        .font(.caption2)
                        .foregroundStyle(Color(white: 0.45))
                        .buttonStyle(.plain)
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
            .foregroundStyle(Color(white: 0.45))
            .padding(36)
            .frame(maxWidth: 480)
            .offset(shifts[shiftIndex])
        }
        .task(id: appState.isWorkerActive) {
            guard appState.isWorkerActive else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                withAnimation(.easeInOut(duration: 2)) { shiftIndex = (shiftIndex + 1) % shifts.count }
            }
        }
    }

    private func line(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            Text(value).monospacedDigit()
        }
        .font(.caption)
    }
}
