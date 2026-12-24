// Keeps WisprWatch running in the background for a while after you use it, so the Bluetooth
// link to the Mac stays up and raising your wrist needs no reconnect.
//
// watchOS only lets an app run in the background during an "extended runtime session".
// We use the physical-therapy kind (runs in the background, up to 1 hour) and manage it as a
// rolling window: every use pushes the end back; once that passes without use, we end the
// session ourselves and the app sleeps normally again. The window is dynamic: 2 minutes after
// a one-off use, plus a minute for every use in the last 15 minutes, up to 10 minutes.
import Foundation
import WatchKit

final class KeepAlive: NSObject, ObservableObject, WKExtendedRuntimeSessionDelegate {
    static let minMinutes = 2.0, maxMinutes = 10.0
    private var uses: [Date] = []

    /// How long to stay up after this use: busier recently = longer.
    private func idleMinutes() -> Double {
        let now = Date()
        uses = uses.filter { now.timeIntervalSince($0) < 15 * 60 }
        // Count separate moments of use, not every swipe/scroll packet (at most one per 20 s).
        if uses.last.map({ now.timeIntervalSince($0) > 20 }) ?? true { uses.append(now) }
        return min(KeepAlive.maxMinutes, KeepAlive.minMinutes + Double(uses.count - 1))
    }

    @Published private(set) var running = false
    /// Called when the window runs out (so the link can hang up and save battery).
    var onExpire: (() -> Void)?

    private var session: WKExtendedRuntimeSession?
    private var startedAt = Date.distantPast
    private var deadline = Date.distantPast
    private var timer: Timer?

    /// Call on every use (wrist raise, tap, swipe, Crown).
    func touch() {
        deadline = Date().addingTimeInterval(idleMinutes() * 60)
        let active = WKApplication.shared().applicationState == .active
        // A session can only be started while the app is on screen. Sessions also end after
        // an hour, so replace an old one while we can, before it runs out.
        if active, let s = session, s.state == .running, Date().timeIntervalSince(startedAt) > 45 * 60 {
            s.invalidate()
            session = nil
        }
        if active, session == nil || (session!.state != .running && session!.state != .scheduled) {
            let s = WKExtendedRuntimeSession()
            s.delegate = self
            session = s
            startedAt = Date()
            s.start()
        }
        scheduleCheck()
    }

    private func scheduleCheck() {
        timer?.invalidate()
        let wait = max(1, deadline.timeIntervalSinceNow + 1)
        timer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            guard let self else { return }
            if Date() >= self.deadline { self.end() } else { self.scheduleCheck() }
        }
    }

    private func end() {
        timer?.invalidate(); timer = nil
        session?.invalidate()
        session = nil
        running = false
        // Only hang up if the app isn't on screen; if it is, the link is in use.
        if WKApplication.shared().applicationState != .active { onExpire?() }
    }

    // MARK: WKExtendedRuntimeSessionDelegate
    func extendedRuntimeSessionDidStart(_ s: WKExtendedRuntimeSession) {
        running = true
    }
    func extendedRuntimeSessionWillExpire(_ s: WKExtendedRuntimeSession) {
        // The hour is almost up; the next wrist raise starts a fresh session.
    }
    func extendedRuntimeSession(_ s: WKExtendedRuntimeSession,
                                didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason,
                                error: Error?) {
        if s === session { session = nil; running = false }
        if WKApplication.shared().applicationState != .active { onExpire?() }
    }
}
