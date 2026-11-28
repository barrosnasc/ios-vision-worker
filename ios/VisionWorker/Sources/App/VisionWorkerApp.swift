import SwiftUI
import UIKit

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
                    else {
                        appState.restoreDisplay()
                        if phase == .background { Task { await appState.stop() } }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    appState.releaseModels()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    appState.restoreDisplay()
                }
        }
    }
}
