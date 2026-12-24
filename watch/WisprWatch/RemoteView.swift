// The whole app: one big button.
//   Tap            Ready -> Listening -> Typed -> Listening ... (Wispr hands-free on/off)
//   Swipe right    Listening: stop and send   Ready/Typed: send (Enter)
//   Swipe left     Listening: cancel (Escape) Ready/Typed: clear the box
//   Swipe up       focus the next Claude message box (split view and other windows)
//   Swipe down     trackpad mode (TrackpadView)
//   Double tap     (pinch, Series 9 and later) start; while listening, stop and send
//   Digital Crown  scroll
import SwiftUI
import WatchKit

enum Phase: String { case ready, listening, typed }

extension Color {
    static let wisprYellow = Color(red: 1.0, green: 0.776, blue: 0.161)   // #FFC629
    static let sendGreen = Color(red: 0.188, green: 0.820, blue: 0.345)  // #30D158
    static let clearRed = Color(red: 1.0, green: 0.271, blue: 0.227)     // #FF453A
}

struct RemoteView: View {
    @EnvironmentObject var link: Link
    var openTrackpad: () -> Void = {}
    // Saved, so the screen survives watchOS restarting the app while you talk
    // (it used to come back on Ready, and swipe right then sent Enter instead of stop and send).
    @AppStorage("phase") private var phase: Phase = .ready
    @AppStorage("startedAt") private var startedAtStamp: Double = 0
    // Wispr takes ~0.3-0.5 s to grab the mic after a tap (and a moment to let go), so for a
    // short while after a tap the Mac's status is allowed to lag behind the screen.
    @State private var startGraceUntil = Date.distantPast
    @State private var stopGraceUntil = Date.distantPast
    private var startedAt: Date { Date(timeIntervalSince1970: startedAtStamp) }
    @State private var drag: CGFloat = 0
    @State private var lift: CGFloat = 0      // swipe up: next Claude message box; down: trackpad
    @State private var armed = false          // past the commit point (haptic already played)
    @GestureState private var touching = false
    @State private var active = false         // a touch is in progress and not finished yet
    @State private var consumed = false       // this touch already sent its swipe
    @State private var lastTranslation = CGSize.zero
    @State private var crown = 0.0
    @State private var lastCrown = 0.0
    @State private var scrollCarry = 0.0      // pixels waiting to be sent
    @State private var scrollScheduled = false

    private let buttonSize: CGFloat = 132
    private let crownPixels = 14.0            // pixels scrolled per Crown "unit"

    var body: some View {
        GeometryReader { geo in
            let threshold = geo.size.width * 0.32
            ZStack {
                reveal
                VStack(spacing: 0) {
                    header
                    Spacer(minLength: 0)
                    doubleTapTarget.offset(x: drag, y: lift)
                    Spacer(minLength: 0)
                    footer
                }
                .padding(.horizontal, 6)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            // One gesture for both tap and swipe, decided when the finger lifts, so a swipe
            // can never also count as a tap (that restarted Wispr after a cancel or send).
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($touching) { _, state, _ in state = true }
                    .onChanged { v in
                        let w0 = v.translation.width, h0 = v.translation.height
                        if consumed {
                            // This touch already sent its swipe; wait for a fresh touch.
                            if max(abs(w0), abs(h0)) < 4 { consumed = false } else { return }
                        }
                        active = true
                        lastTranslation = v.translation
                        let w = v.translation.width, h = v.translation.height
                        // Up or down swipe (decided by whichever direction moves first).
                        if lift != 0 || (drag == 0 && abs(h) > 8 && abs(h) > abs(w)) {
                            lift = h * 0.6
                            if lift == 0 { lift = 0.1 }
                            let past = abs(h) > threshold
                            if past != armed { armed = past; if past { WKInterfaceDevice.current().play(.click) } }
                            // Same as sideways: reaching the edge counts as letting go.
                            let y = v.location.y
                            // (The finger often leaves the screen before it gets near the bottom
                            // edge, so a long enough swipe also counts.)
                            if past && (y < 24 || y > geo.size.height - 24 || abs(h) > geo.size.height * 0.42) {
                                consumed = true
                                finish(threshold: threshold, width: geo.size.width)
                            }
                            return
                        }
                        guard abs(w) > 8 || drag != 0 else { return }
                        drag = w
                        let past = abs(drag) > threshold
                        if past != armed {
                            armed = past
                            if past { WKInterfaceDevice.current().play(.click) }
                        }
                        // Reaching the screen edge sends right away. When a finger runs off the
                        // edge, watchOS often never reports the touch ending, so waiting for the
                        // lift left the screen stuck on Send or Clear.
                        let x = v.location.x
                        if past && (x < 10 || x > geo.size.width - 10 || abs(w) > geo.size.width * 0.62) {
                            consumed = true
                            finish(threshold: threshold, width: geo.size.width)
                        }
                    }
                    .onEnded { v in
                        lastTranslation = v.translation
                        finish(threshold: threshold, width: geo.size.width)
                    }
            )
            // watchOS sometimes cancels a touch instead of ending it (often when the finger
            // slides off the screen edge mid-swipe). onEnded never runs then, which used to
            // leave the screen stuck green or red. A cancelled touch now finishes the same way.
            .onChange(of: touching) { _, now in
                if !now { consumed = false }
                if !now && active { finish(threshold: threshold, width: geo.size.width) }
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .focusable()
        .digitalCrownRotation($crown, from: -1_000_000, through: 1_000_000, by: 1,
                              sensitivity: .high, isContinuous: true, isHapticFeedbackEnabled: false)
        .onChange(of: crown) { _, newValue in
            scrollCarry += (newValue - lastCrown) * crownPixels
            lastCrown = newValue
            scheduleScroll()
        }
        .background(Color.black)
        // The Mac knows whether Wispr is really listening (it holds the mic); follow it.
        .onChange(of: link.wisprListening) { _, now in applyMacStatus(now) }
        .onAppear {
            // A saved "listening" from long ago is stale (Wispr has surely stopped by now).
            if phase != .ready && Date().timeIntervalSince(startedAt) > 15 * 60 { phase = .ready }
            // Back from the trackpad: catch up with whatever Wispr did meanwhile.
            applyMacStatus(link.wisprListening)
        }
    }

    // MARK: pieces

    @ViewBuilder private var reveal: some View {
        if drag > 0 {
            Color.sendGreen.overlay(alignment: .leading) {
                label(phase == .listening ? "Send" : "Send", system: "return", color: Color(red: 0.04, green: 0.18, blue: 0.09))
                    .padding(.leading, 16)
            }
            .ignoresSafeArea()
        } else if drag < 0 {
            Color.clearRed.overlay(alignment: .trailing) {
                label(phase == .listening ? "Cancel" : "Clear",
                      system: phase == .listening ? "xmark" : "delete.left",
                      color: Color(red: 0.23, green: 0.04, blue: 0.03))
                    .padding(.trailing, 16)
            }
            .ignoresSafeArea()
        }
    }

    private func label(_ text: String, system: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Image(systemName: system).font(.system(size: 22, weight: .bold))
            Text(text).font(.system(size: 20, weight: .heavy))
        }
        .foregroundStyle(color)
    }

    private var header: some View {
        HStack {
            HStack(spacing: 4) {
                Circle().frame(width: 7, height: 7)
                Text(phase == .listening ? "Listening" : (link.connected ? "Mac" : "Connecting"))
            }
            .foregroundStyle(phase == .listening ? Color.wisprYellow : (link.connected ? Color.gray : Color.orange))
            Spacer()
            if phase == .listening {
                TimelineView(.periodic(from: startedAt, by: 1)) { ctx in
                    let s = Int(ctx.date.timeIntervalSince(startedAt))
                    Text(String(format: "%d:%02d", s / 60, s % 60)).monospacedDigit()
                }
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .opacity(drag == 0 ? 1 : 0)
    }

    // Double tap (pinching thumb and finger, Series 9 and later) presses the big button:
    // while listening it stops and sends; otherwise it starts dictating.
    // Touches still go to the screen-wide gesture, so the Button only serves the double tap.
    @ViewBuilder private var doubleTapTarget: some View {
        if #available(watchOS 11.0, *) {
            Button(action: doubleTapped) { bigButton }
                .buttonStyle(.plain)
                .allowsHitTesting(false)
                .handGestureShortcut(.primaryAction)
        } else {
            bigButton
        }
    }

    private func doubleTapped() {
        guard drag == 0, lift == 0 else { return }   // ignore it mid-swipe
        if phase == .listening { swiped(right: true) } else { tap() }
    }

    @ViewBuilder private var bigButton: some View {
        switch phase {
        case .ready:
            Circle().fill(Color(white: 0.17))
                .frame(width: buttonSize, height: buttonSize)
                .overlay(buttonContent(icon: "mic.fill", text: "Tap to talk", color: .white))
        case .listening:
            Circle().fill(Color.wisprYellow)
                .frame(width: buttonSize, height: buttonSize)
                .background(Circle().fill(Color.wisprYellow.opacity(0.22)).frame(width: buttonSize + 16, height: buttonSize + 16))
                .overlay(buttonContent(icon: "waveform", text: "Tap to stop", color: .black))
        case .typed:
            Circle().fill(Color.black)
                .overlay(Circle().stroke(Color.white, lineWidth: 3))
                .frame(width: buttonSize, height: buttonSize)
                .overlay(buttonContent(icon: "checkmark", text: "Typed", color: .white))
        }
    }

    private func buttonContent(icon: String, text: String, color: Color) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 28, weight: .bold))
            Text(text).font(.system(size: 14, weight: .bold))
        }
        .foregroundStyle(color)
    }

    private var footer: some View {
        Group {
            switch phase {
            case .ready: Text("← clear · send →").foregroundStyle(.gray)
            case .listening: Text("← cancel · send →").foregroundStyle(.gray)
            case .typed: Text("← clear · send →").foregroundStyle(.white)
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(.bottom, 10)
        .opacity(drag == 0 ? 1 : 0)
    }

    // MARK: actions

    // Called once per touch, when the finger lifts or watchOS cancels the touch.
    private func finish(threshold: CGFloat, width: CGFloat) {
        guard active else { return }
        active = false
        armed = false
        let dx = lastTranslation.width, dy = lastTranslation.height
        let moved = max(abs(dx), abs(dy))
        if moved < 12 && drag == 0 && lift == 0 { tap(); return }
        if lift != 0 {
            if -dy > threshold {
                link.send(.nextBox) { WKInterfaceDevice.current().play(.failure) }
                WKInterfaceDevice.current().play(.directionUp)
            } else if dy > threshold {
                WKInterfaceDevice.current().play(.directionDown)
                lift = 0
                openTrackpad()
                return
            }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { lift = 0 }
            return
        }
        if abs(dx) > threshold {
            let right = dx > 0
            withAnimation(.easeOut(duration: 0.15)) { drag = right ? width : -width }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                swiped(right: right)
                drag = 0
            }
        } else {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { drag = 0 }
        }
    }

    // A command that never reached the Mac: put the screen back and buzz.
    private func failed(back to: Phase) {
        phase = to
        WKInterfaceDevice.current().play(.failure)
    }

    private func applyMacStatus(_ listening: Bool?) {
        guard let listening else { return }
        if listening {
            if phase != .listening && Date() > stopGraceUntil {
                phase = .listening
                startedAtStamp = Date().timeIntervalSince1970
            }
        } else if phase == .listening && Date() > startGraceUntil {
            phase = .typed   // Wispr stopped (from the keyboard, a time limit, ...)
        }
    }

    private func tap() {
        let before = phase
        link.send(.toggle) { failed(back: before) }
        switch phase {
        case .ready, .typed:
            startGraceUntil = Date().addingTimeInterval(1.6)
            // If Wispr still hasn't taken the mic by then, it didn't start.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.7) {
                if phase == .listening && link.wisprListening == false { failed(back: before) }
            }
            phase = .listening
            startedAtStamp = Date().timeIntervalSince1970
            WKInterfaceDevice.current().play(.start)
        case .listening:
            stopGraceUntil = Date().addingTimeInterval(0.8)
            phase = .typed
            WKInterfaceDevice.current().play(.stop)
        }
    }

    private func swiped(right: Bool) {
        let before = phase
        let fail = { failed(back: before) }
        switch (phase, right) {
        case (.listening, true): link.send(.stopAndSend, onFail: fail); WKInterfaceDevice.current().play(.success)
        case (.listening, false): link.send(.escape, onFail: fail); WKInterfaceDevice.current().play(.retry)
        case (.typed, true), (.ready, true): link.send(.enter, onFail: fail); WKInterfaceDevice.current().play(.success)
        case (.typed, false), (.ready, false): link.send(.clear, onFail: fail); WKInterfaceDevice.current().play(.retry)
        }
        phase = .ready
    }

    // Send Crown movement in small batches (about 30 per second).
    private func scheduleScroll() {
        guard !scrollScheduled else { return }
        scrollScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.033) {
            scrollScheduled = false
            // Turning the Crown up moves the page like a Watch list does: content goes up.
            let units = Int((-scrollCarry / 4).rounded(.towardZero))
            guard units != 0 else { return }
            let clamped = max(-127, min(127, units))
            scrollCarry += Double(clamped * 4)
            link.send(.scroll, arg: Int8(clamped), reliable: false)
            if abs(scrollCarry) >= 4 { scheduleScroll() }
        }
    }
}
