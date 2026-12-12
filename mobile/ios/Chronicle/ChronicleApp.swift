import SwiftUI

@main
struct ChronicleApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .tint(ChronicleTheme.accent)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task {
                    await model.handleAppBecameActive()
                }
            }
        }
    }
}
