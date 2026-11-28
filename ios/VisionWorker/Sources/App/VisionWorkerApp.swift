import SwiftUI

@main
struct VisionWorkerApp: App {
    @StateObject private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            OLEDStatusView(appState: appState)
                .preferredColorScheme(.dark)
                .task { if scenePhase == .active { appState.start() } }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { appState.start() }
                    else if phase == .background { Task { await appState.stop() } }
                }
        }
    }
}
