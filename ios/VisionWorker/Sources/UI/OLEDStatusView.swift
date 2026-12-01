import SwiftUI
import UIKit

struct OLEDStatusView: View {
    @ObservedObject var appState: AppState
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if appState.isSleepMode {
                SleepScreensaver(appState: appState)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    operationalHeader

                    pagePicker
                    if appState.uiPage == .accesses || appState.uiPage == .metadata { accessNavigation }
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                if let input = appState.oledInput {
                                    if appState.uiPage == .metadata { metadataDetails(input) }
                                    if appState.uiPage == .accesses { accessCards(input) }
                                    else { customLayout(appState.uiPage == .queue ? HUDPresentation.layout(input) : appState.oledLayout ?? HUDPresentation.layout(input)) }
                                    if appState.uiPage == .network { appPreferences }
                                    if appState.uiPage == .overview || appState.uiPage == .usage { slotStatistics(input) }
                                } else { Text(appState.serverMessage).font(.body) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("page-top")
                            .padding(.horizontal, 5)
                            .padding(.vertical, 6)

                        }
                        .scrollIndicators(.visible)
                        .onChange(of: appState.uiPage) { _, _ in proxy.scrollTo("page-top", anchor: .top) }
                        .onChange(of: appState.selectedAccessID) { _, _ in proxy.scrollTo("page-top", anchor: .top) }
                    }
                    footer
                }
                .foregroundStyle(Color(white: 0.78))
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .frame(maxWidth: 540, maxHeight: .infinity, alignment: .top)
            }
        }
        .background(InteractionObserver { shouldWake in appState.userInteracted(wake: shouldWake) })
    }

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
                Text(input.activeJob.map { active in
                    active.state == "cancelling" ? "Cancelamento solicitado · aguardando saída" :
                        "\(input.modelObservation.phase == .idle ? "Processando" : input.modelObservation.phase.title)\(input.modelObservation.requestedModel.map { " · \($0.uppercased())" } ?? "")"
                } ?? "Aguardando requisições")
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                    .frame(height: UIFont.preferredFont(forTextStyle: .body).lineHeight * 2, alignment: .topLeading)
                Text("Slot: \(input.activeModel?.uppercased() ?? "vazio") · Fila: \(input.queueDepth) aguardando")
                    .font(.callout).monospacedDigit()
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
                .disabled(appState.accessPage == 0 && appState.followsLatestAccesses)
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
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 9) {
                        if !section.title.isEmpty { Text(section.title).font(sectionTitleStyle.font).tracking(CGFloat(sectionTitleStyle.tracking)).foregroundStyle(Color(white: 0.66)) }
                        ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                            line(row).foregroundStyle(toneColor(row.tone))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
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

    private func accessCards(_ input: OLEDUIInput) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Acessos · toque para ver Dados").font(.footnote)
            ForEach(Array(input.recentAccesses.reversed().dropFirst(input.accessPage * 4).prefix(4)), id: \.jobID) { access in
                Button { appState.openAccess(id: access.jobID) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        if appState.previewEnabled {
                            if let preview = appState.previews.preview(for: access.jobID) {
                                Image(decorative: preview.image, scale: 1).resizable().scaledToFit().frame(width: 64, height: 64)
                            } else { Image(systemName: "photo").foregroundStyle(Color(white: 0.4)).frame(width: 64, height: 64) }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(HUDPresentation.profile(access)).font(.subheadline.weight(.medium))
                            Text("\(HUDPresentation.result(access.state)) · \(HUDPresentation.time(access.durationMS))").font(.callout)
                            Text("\(String(access.jobID.prefix(8))) · \(access.width.map(String.init) ?? "—") × \(access.height.map(String.init) ?? "—")").font(.footnote)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right").font(.footnote)
                    }
                    .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Abre os dados e o preview deste acesso")
            }
            if input.recentAccesses.isEmpty { Text("Nenhuma requisição") }
        }
    }

    @ViewBuilder
    private func metadataDetails(_ input: OLEDUIInput) -> some View {
        if let trace = appState.selectedAccess {
            let access = OLEDUIInput.Access(trace)
            if appState.previewEnabled, let preview = appState.previews.preview(for: access.jobID) {
                PreviewDetail(preview: preview).id(access.jobID)
            } else {
                Text(appState.previewEnabled ? "Preview indisponível em RAM: fora dos oito acessos recentes, imagem não decodificável ou buffer liberado por memória." : "Ative Preview de imagens em RAM em Rede antes de enviar a imagem.")
                    .font(.footnote)
            }
            DisclosureGroup("Metadados e pedido completos") {
                Text(detailText(access)).font(.footnote.monospaced()).textSelection(.enabled)
            }.font(.subheadline).id(access.jobID)
        } else { Text("Selecione um acesso em Acessos. O registro pode ter saído do histórico em RAM.").font(.callout) }
    }
    private func slotStatistics(_ input: OLEDUIInput) -> some View {
        let metrics = input.modelObservation.slotMetrics
        return VStack(alignment: .leading, spacing: 6) {
            Text("Trocas de slot: \(metrics.switches) · cargas frias: \(metrics.coldLoads)")
            Text("Última carga fria: \(HUDPresentation.time(metrics.lastColdLoadMS))")
            Text("Cancelamentos solicitados: \(input.cancellationRequests) · finalizados: \(input.cancelledJobs)")
            if metrics.thrashing { Text("Trocas consecutivas: possível thrashing").foregroundStyle(.orange) }
        }.font(.callout)
    }

    private var appPreferences: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Preferências do app").font(.headline)
            Toggle("Preview de imagens em RAM", isOn: $appState.previewEnabled)
            Text("Sleep: \(Int(appState.sleepSpeed)) pt/s · automático após 2 min")
            Slider(value: $appState.sleepSpeed, in: 5...80, step: 1).accessibilityLabel("Velocidade do Sleep em pontos por segundo")
            Text("Catálogo YOLO").font(.headline)
            ForEach(appState.snapshot?.yoloModels ?? [], id: \.role) { model in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(appState.snapshot?.activeModel == model.role ? "● " : "")\(model.role) · \(model.installed ? "instalado" : "ausente")")
                        .fontWeight(appState.snapshot?.activeModel == model.role ? .bold : .regular)
                    Text("coreml_verified: \(model.coremlVerified.map { String($0) } ?? "desconhecido") · \(model.classNames.count) classes")
                    Text(model.classNames.prefix(8).joined(separator: ", ") + (model.classNames.count > 8 ? "…" : ""))
                }.font(.callout)
            }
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
