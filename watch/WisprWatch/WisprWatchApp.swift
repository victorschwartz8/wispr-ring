import SwiftUI

@main
struct WisprWatchApp: App {
    @StateObject private var link = Link()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RemoteView()
                .environmentObject(link)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { link.wake() }
                }
        }
    }
}
