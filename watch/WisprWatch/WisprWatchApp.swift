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
                    // Not on .inactive: that's also the dimmed Always On screen, where
                    // keeping the link makes the next raise instant.
                    if phase == .active { link.wake() }
                    if phase == .background { link.sleep() }
                }
        }
    }
}
