import SwiftUI

struct OLEDStatusView: View {
    @ObservedObject var appState: AppState
    @State private var shiftIndex = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    private let shifts: [CGSize] = [.zero, CGSize(width: 5, height: 3), CGSize(width: -4, height: 5), CGSize(width: -5, height: -3), CGSize(width: 4, height: -5)]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                operationalHeader
                    .offset(contentShift)
                pagePicker
                if appState.uiPage == .accesses || appState.uiPage == .metadata { accessNavigation }
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let input = appState.oledInput {
                            customLayout(appState.oledLayout ?? HUDPresentation.layout(input))
                            if appState.uiPage == .metadata { metadataDetails(input) }
                        } else { Text(appState.serverMessage).font(.body) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 6)
                    .offset(contentShift)
                }
                .scrollIndicators(.visible)
                footer
            }
            .foregroundStyle(Color(white: 0.78))
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .frame(maxWidth: 540)
        }
        .task(id: appState.isSleepMode) {
            shiftIndex = 0
            guard appState.isSleepMode else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 2)) { shiftIndex = (shiftIndex + 1) % shifts.count }
            }
        }
    }

    private var contentShift: CGSize { appState.isSleepMode ? shifts[shiftIndex] : .zero }

    private var titleStyle: OLEDFontSpec {
        appState.oledLayout?.typography?.title ?? OLEDFontSpec(textStyle: .title2, weight: .semibold)
    }
    private var pageTitleStyle: OLEDFontSpec {
        appState.oledLayout?.typography?.pageTitle ?? OLEDFontSpec(textStyle: .footnote, weight: .medium)
    }
    private var sectionTitleStyle: OLEDFontSpec {
        appState.oledLayout?.typography?.sectionTitle ?? OLEDFontSpec(textStyle: .subheadline, weight: .medium)
    }

    private var operationalHeader: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let input = appState.oledInput {
                Text(HUDPresentation.availability(input))
                    .font(titleStyle.font).tracking(CGFloat(titleStyle.tracking))
                    .foregroundStyle(input.state == "conserving" || input.listenerState == "failed" ? Color(white: 0.94) : Color(white: 0.85))
                if let active = input.activeJob {
                    Text(active.state == "cancelling" ? "Cancelamento solicitado · aguardando saída" :
                         "\(input.modelObservation.phase == .idle ? "Processando" : input.modelObservation.phase.title)\(input.modelObservation.requestedModel.map { " · \($0.uppercased())" } ?? "")")
                        .font(.body.weight(.medium))
                }
                Text("Slot: \(input.activeModel?.uppercased() ?? "vazio") · Fila: \(input.queueDepth) aguardando")
                    .font(.callout).monospacedDigit()
                if input.hudReason.isEmpty == false { Text("HUD nativo · \(input.hudReason)").font(.footnote).foregroundStyle(Color(white: 0.62)) }
            } else { Text("INICIANDO").font(titleStyle.font).tracking(CGFloat(titleStyle.tracking)) }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    private var pagePicker: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: typeSize.isAccessibilitySize ? 2 : 3), spacing: 2) {
            ForEach(OLEDPage.allCases, id: \.self) { page in
                Button { appState.selectPage(page) } label: {
                    Text(page.title).font(.subheadline.weight(appState.uiPage == page ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(Color(white: appState.uiPage == page ? 0.9 : 0.62))
                        .overlay(alignment: .bottom) {
                            if appState.uiPage == page { Rectangle().fill(Color(white: 0.65)).frame(height: 1) }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(appState.uiPage == page ? .isSelected : [])
            }
        }
    }

    private var accessNavigation: some View {
        HStack {
            Button("Anteriores") { appState.selectAccessPage(appState.accessPage + 1) }
                .disabled(appState.accessPage >= appState.maximumAccessPage)
            Spacer(minLength: 4)
            Text("\(appState.accessPage + 1)/\(appState.maximumAccessPage + 1)").monospacedDigit()
            Spacer(minLength: 4)
            Button("Recentes") { appState.selectAccessPage(appState.accessPage - 1) }
                .disabled(appState.accessPage == 0)
        }
        .font(.subheadline)
        .buttonStyle(HUDButtonStyle())
    }

    // Stable native actions: a Wasm module never hides cancellation or wake-up.
    private var footer: some View {
        HStack {
            if let active = appState.snapshot?.jobs.first(where: { $0.state == .running || $0.state == .cancelling }) {
                Button(active.state == .cancelling ? "Cancelando…" : "Cancelar job") { appState.cancelRunningJob() }
                    .disabled(active.state == .cancelling)
            }
            Spacer(minLength: 8)
            Button(appState.isSleepMode ? "Acordar" : "Sleep") {
                if appState.isSleepMode { appState.wakeUp() } else { appState.enterSleepMode() }
            }
            .accessibilityHint(appState.isSleepMode ? "Restaura o brilho anterior" : "Limita brilho a 12%; o worker continua ativo")
        }
        .font(.body.weight(.medium))
        .buttonStyle(HUDButtonStyle())
    }

    private func customLayout(_ layout: OLEDLayout) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            // Page numbers and IDs are not the primary operational headline.
            if let title = layout.title { Text(title).font(pageTitleStyle.font).tracking(CGFloat(pageTitleStyle.tracking)).foregroundStyle(Color(white: 0.62)) }
            ForEach(Array((layout.sections ?? [OLEDSection(title: "", rows: layout.rows)]).enumerated()), id: \.offset) { _, section in
                VStack(alignment: .leading, spacing: 9) {
                    if !section.title.isEmpty { Text(section.title).font(sectionTitleStyle.font).tracking(CGFloat(sectionTitleStyle.tracking)).foregroundStyle(Color(white: 0.66)) }
                    ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                        line(row).foregroundStyle(toneColor(row.tone))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func line(_ row: OLEDRow) -> some View {
        if !row.value.isEmpty && row.value.allSatisfy({ "▁▂▃▄▅▆▇█·".contains($0) }) {
            VStack(alignment: .leading, spacing: 5) {
                Text(row.label).font(.footnote)
                Text(row.value).font(.system(.body, design: .monospaced)).lineLimit(1)
                    .minimumScaleFactor(0.7).accessibilityLabel("\(row.label). Gráfico; valores e escala nas próximas linhas")
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(row.label).font(.callout).fixedSize()
                    Spacer(minLength: 0)
                    Text(row.value).font(.body).monospacedDigit().fixedSize().layoutPriority(1)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.label).font(.footnote).foregroundStyle(Color(white: 0.64))
                    Text(row.value).font(.body).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func metadataDetails(_ input: OLEDUIInput) -> some View {
        if let access = input.recentAccesses.reversed().dropFirst(input.accessPage).first {
            DisclosureGroup("Metadados e pedido completos") {
                Text(detailText(access)).font(.footnote.monospaced()).textSelection(.enabled)
            }.font(.subheadline)
        }
    }
    private func detailText(_ access: OLEDUIInput.Access) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(access) else { return "Dados indisponíveis" }
        return String(decoding: data, as: UTF8.self)
    }
    private func toneColor(_ tone: OLEDRowTone) -> Color {
        switch tone { case .normal: Color(white: 0.78); case .accent: Color(white: 0.88); case .warning: Color(white: 0.98); case .muted: Color(white: 0.64) }
    }
}

private struct HUDButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(.horizontal, 6).frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle()).opacity(enabled ? (configuration.isPressed ? 0.65 : 1) : 0.4)
    }
}

private extension OLEDFontSpec {
    var font: Font {
        let style: Font.TextStyle = switch textStyle {
        case .largeTitle: .largeTitle
        case .title: .title
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .body: .body
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption
        case .caption2: .caption2
        }
        let fontDesign: Font.Design = switch design {
        case .standard: .default
        case .monospaced: .monospaced
        case .rounded: .rounded
        case .serif: .serif
        }
        let fontWeight: Font.Weight = switch weight {
        case .light: .light
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        }
        return .system(style, design: fontDesign).weight(fontWeight)
    }
}
