import SwiftUI

struct SleepScreensaver: View {
    @ObservedObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var origin = Date()
    @State private var blockSize = CGSize.zero

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation(minimumInterval: reduceMotion ? 30 : 1.0 / 30)) { timeline in
                let elapsed = max(0, timeline.date.timeIntervalSince(origin))
                let time = reduceMotion ? floor(elapsed / 30) * 30 : elapsed
                let speed = reduceMotion ? 0.25 : appState.sleepSpeed
                let fit = min(1, geometry.size.height / max(1, blockSize.height))
                let effective = CGSize(width: blockSize.width * fit, height: blockSize.height * fit)
                VStack(spacing: 8) {
                    Text(status).font(.headline)
                    Text(activity).font(.callout)
                    Text("Slot: \(appState.snapshot?.activeModel ?? "vazio") · Fila: \(appState.snapshot?.queueDepth ?? 0)")
                    Text("Concluídos: \(appState.snapshot?.completedJobs ?? 0)")
                    Text("Toque em qualquer lugar para acordar").font(.footnote)
                }
                .multilineTextAlignment(.center)
                .foregroundStyle(Color(white: 0.6))
                .padding(12)
                .frame(width: max(1, min(300, geometry.size.width - 24)))
                .background(GeometryReader { proxy in Color.clear.preference(key: SleepBlockSize.self, value: proxy.size) })
                .scaleEffect(fit)
                .position(
                    x: effective.width / 2 + CGFloat(ScreensaverMotion.coordinate(elapsed: time, speed: speed * 0.8, extent: Double(max(0, geometry.size.width - effective.width)))),
                    y: effective.height / 2 + CGFloat(ScreensaverMotion.coordinate(elapsed: time, speed: speed * 0.6, extent: Double(max(0, geometry.size.height - effective.height))))
                )
            }
            .onPreferenceChange(SleepBlockSize.self) { size in
                Task { @MainActor in blockSize = size }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { appState.wakeUp() }
        .accessibilityAction(named: "Acordar") { appState.wakeUp() }
    }

    private var status: String {
        guard appState.isWorkerActive else { return "INDISPONÍVEL" }
        switch appState.snapshot?.state {
        case .conserving: return "CONSERVANDO"
        case .busy: return "OCUPADO"
        default: return "PRONTO"
        }
    }
    private var activity: String {
        if let job = appState.snapshot?.jobs.first(where: { $0.state == .running || $0.state == .cancelling }) {
            return "\(job.state == .cancelling ? "Cancelando" : appState.snapshot?.modelObservation.phase.title ?? "Processando") · \(job.jobID.uuidString.prefix(8))"
        }
        return appState.serverMessage
    }
}

private struct SleepBlockSize: PreferenceKey {
    static let defaultValue = CGSize.zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

struct PreviewDetail: View {
    let preview: ImagePreview
    @State private var showBoxes = true
    var body: some View {
        VStack(alignment: .leading) {
            if preview.modelRole.map(YOLOMetadata.roles.contains) == true {
                Toggle("Caixas YOLO: \(showBoxes ? "on" : "off")", isOn: $showBoxes)
            }
            Image(decorative: preview.image, scale: 1).resizable()
                .aspectRatio(CGFloat(preview.image.width) / CGFloat(preview.image.height), contentMode: .fit)
                .frame(maxWidth: .infinity)
                .overlay {
                    if showBoxes {
                        GeometryReader { proxy in
                            ForEach(Array(preview.detections.enumerated()), id: \.offset) { _, detection in
                                let box = detection.bboxNorm
                                Rectangle().stroke(.green, lineWidth: 1)
                                    .overlay(alignment: .topLeading) { Text(detection.label).font(.caption2).foregroundStyle(.green).lineLimit(1) }
                                    .frame(width: CGFloat(box.width) * proxy.size.width, height: CGFloat(box.height) * proxy.size.height)
                                    .position(x: CGFloat(box.x + box.width / 2) * proxy.size.width, y: CGFloat(box.y + box.height / 2) * proxy.size.height)
                            }
                        }.clipped()
                    }
                }
        }
    }
}
