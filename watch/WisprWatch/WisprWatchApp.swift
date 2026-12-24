import SwiftUI
import WidgetKit

@main
struct WisprWatchApp: App {
    @StateObject private var link = Link()
    @StateObject private var keepAlive = KeepAlive()
    @Environment(\.scenePhase) private var scenePhase

    // The complication's timeline never changes, so watchOS keeps showing its old drawing
    // after an update. Ask it to redraw whenever the app starts.
    init() { WidgetCenter.shared.reloadAllTimelines() }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(link)
                .onAppear {
                    link.onUse = { [weak keepAlive] in keepAlive?.touch() }
                    keepAlive.onExpire = { [weak link] in link?.sleep() }
                }
                .onChange(of: scenePhase) { _, phase in
                    // Not on .inactive: that's also the dimmed Always On screen, where
                    // keeping the link makes the next raise instant.
                    if phase == .active { link.wake(); keepAlive.touch() }
                    // While the keep-alive window is open, stay connected in the background.
                    if phase == .background && !keepAlive.running { link.sleep() }
                }
        }
    }
}

// The remote, or the trackpad (swipe down on the remote to open it).
struct RootView: View {
    @State private var trackpad = false
    var body: some View {
        if trackpad {
            TrackpadView { trackpad = false }
        } else {
            RemoteView { trackpad = true }
        }
    }
}
