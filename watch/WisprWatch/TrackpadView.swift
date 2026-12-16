// Trackpad mode: the whole screen (all but the Done button) moves the Mac's pointer.
//   Slide             move the pointer (faster slides go farther)
//   Tap               click; two quick taps double-click
//   Hold, then slide  drag (a tick when the button goes down; lift to drop)
//   Hold still, lift  right-click
//   Digital Crown     scroll under the pointer
// Done, or 10 seconds untouched, goes back to the remote.
import SwiftUI
import WatchKit

extension Color {
    static let padBlue = Color(red: 0.039, green: 0.518, blue: 1.0)   // #0A84FF
}

struct TrackpadView: View {
    @EnvironmentObject var link: Link
    var done: () -> Void

    @GestureState private var touching = false
    @State private var active = false          // a touch is in progress
    @State private var ignoreUntilLift = false // this touch already ended (ran off the edge)
    @State private var touchID = 0
    @State private var startedAt = Date()
    @State private var last = CGPoint.zero
    @State private var lastTime = Date()
    @State private var finger: CGPoint?
    @State private var moved: CGFloat = 0      // total distance this touch, in points
    @State private var held = false            // held still long enough (tick played)
    @State private var dragging = false        // button is down on the Mac
    @State private var lastTapAt = Date.distantPast
    @State private var lastActivity = Date()

    // Pointer movement waiting to be sent (Mac pixels): sent as soon as Bluetooth has room,
    // at most every 15 ms.
    @State private var lastSent = Date.distantPast
    @State private var carryX = 0.0
    @State private var carryY = 0.0
    @State private var moveScheduled = false

    @State private var crown = 0.0
    @State private var lastCrown = 0.0
    @State private var scrollCarry = 0.0
    @State private var scrollScheduled = false

    private let deadZone: CGFloat = 6          // below this a touch is still a tap or a hold
    private let holdTime = 0.45
    private let idleTimeout = 10.0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                (dragging ? Color.padBlue : Color.black).ignoresSafeArea()
                pad(size: geo.size)
                if let f = finger {
                    Circle().fill(dragging ? Color.white : Color.padBlue)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill((dragging ? Color.white : Color.padBlue).opacity(0.28)).frame(width: 40, height: 40))
                        .position(f)
                        .allowsHitTesting(false)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "cursorarrow").font(.system(size: 26, weight: .bold))
                        Text("Slide anywhere").font(.system(size: 14, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .allowsHitTesting(false)
                }
                VStack {
                    header
                    Spacer()
                    Text(dragging ? "Dragging" : (finger == nil ? "slide · tap · hold" : "moving"))
                        .font(.system(size: 12, weight: dragging ? .bold : .regular))
                        .foregroundStyle(dragging ? .white : .gray)
                        .padding(.bottom, 10)
                        .allowsHitTesting(false)
                }
                .padding(.horizontal, 6)
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .focusable()
        .digitalCrownRotation($crown, from: -1_000_000, through: 1_000_000, by: 1,
                              sensitivity: .high, isContinuous: true, isHapticFeedbackEnabled: false)
        .onChange(of: crown) { _, v in
            scrollCarry += (v - lastCrown) * 14
            lastCrown = v
            lastActivity = Date()
            scheduleScroll()
        }
        .onChange(of: touching) { _, now in
            if !now {
                if active { endTouch() }
                ignoreUntilLift = false
            }
        }
        .task {
            // Back to the remote after a while without use (never in the middle of a touch).
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if !active && !dragging && Date().timeIntervalSince(lastActivity) > idleTimeout { done(); return }
            }
        }
        .onDisappear { if dragging { link.send(.button, arg: 0) } }
    }

    private var header: some View {
        HStack {
            Button(action: close) {
                Text("Done").font(.system(size: 13, weight: .bold))
                    .foregroundStyle(dragging ? .white : Color.padBlue)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(dragging ? Color.white.opacity(0.22) : Color(red: 0.12, green: 0.16, blue: 0.22)))
            }
            .buttonStyle(.plain)
            Spacer()
            HStack(spacing: 4) {
                Circle().frame(width: 7, height: 7)
                Text(dragging ? "Holding" : (link.wisprListening == true ? "Listening" : (link.connected ? "Mac" : "Connecting")))
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(dragging ? .white : (link.wisprListening == true ? Color.wisprYellow : (link.connected ? .gray : .orange)))
            .allowsHitTesting(false)
        }
    }

    private func pad(size: CGSize) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($touching) { _, state, _ in state = true }
                    .onChanged { v in
                        if ignoreUntilLift { return }
                        let p = v.location
                        // watchOS often never reports a finger that slides off the screen edge
                        // as lifted; treat reaching the edge as lifting.
                        if active && (p.x < 3 || p.y < 3 || p.x > size.width - 3 || p.y > size.height - 3) {
                            endTouch(); ignoreUntilLift = true; return
                        }
                        if !active { beginTouch(at: p); return }
                        let now = Date()
                        let dx = p.x - last.x, dy = p.y - last.y
                        let dt = max(now.timeIntervalSince(lastTime), 0.008)
                        last = p; lastTime = now; finger = p; lastActivity = now
                        moved += hypot(dx, dy)
                        guard moved >= deadZone else { return }
                        if held && !dragging {
                            dragging = true
                            link.send(.button, arg: 1) { dragging = false; WKInterfaceDevice.current().play(.failure) }
                        }
                        // Faster slides go farther, like a laptop trackpad.
                        let speed = hypot(dx, dy) / dt                  // points per second
                        let gain = min(9, 2.2 + speed / 110)
                        carryX += dx * gain
                        carryY += dy * gain
                        scheduleMove()
                    }
                    .onEnded { _ in if active { endTouch() } }
            )
    }

    private func beginTouch(at p: CGPoint) {
        active = true
        touchID += 1
        let id = touchID
        startedAt = Date(); last = p; lastTime = Date(); finger = p
        moved = 0; held = false; dragging = false
        lastActivity = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + holdTime) {
            guard active, touchID == id, moved < deadZone else { return }
            held = true
            WKInterfaceDevice.current().play(.click)
        }
    }

    private func endTouch() {
        guard active else { return }
        active = false
        finger = nil
        lastActivity = Date()
        if dragging {
            flushMove()
            dragging = false
            link.send(.button, arg: 0) { WKInterfaceDevice.current().play(.failure) }
            WKInterfaceDevice.current().play(.click)
        } else if moved < deadZone {
            if held {
                link.send(.click, arg: 1) { WKInterfaceDevice.current().play(.failure) }
            } else {
                // A second tap soon after the first makes it a double-click.
                let double = Date().timeIntervalSince(lastTapAt) < 0.35
                link.send(.click, arg: double ? 2 : 0) { WKInterfaceDevice.current().play(.failure) }
                lastTapAt = double ? .distantPast : Date()
            }
            WKInterfaceDevice.current().play(.click)
        }
        held = false
    }

    private func close() {
        if dragging { link.send(.button, arg: 0); dragging = false }
        done()
    }

    // MARK: sending

    private func scheduleMove() {
        guard !moveScheduled else { return }
        let wait = 0.015 - Date().timeIntervalSince(lastSent)
        if wait <= 0 && link.canStream { flushMove(); return }
        moveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(wait, 0.008)) {
            moveScheduled = false
            flushMove()
        }
    }

    private func flushMove() {
        guard link.connected else { carryX = 0; carryY = 0; return }
        guard link.canStream else { scheduleMove(); return }
        let x = max(-127, min(127, Int(carryX.rounded(.towardZero))))
        let y = max(-127, min(127, Int(carryY.rounded(.towardZero))))
        guard x != 0 || y != 0 else { return }
        carryX -= Double(x); carryY -= Double(y)
        link.send(.move, arg: Int8(x), arg2: Int8(y), reliable: false)
        lastSent = Date()
        if abs(carryX) >= 1 || abs(carryY) >= 1 { scheduleMove() }
    }

    private func scheduleScroll() {
        guard !scrollScheduled else { return }
        scrollScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.033) {
            scrollScheduled = false
            let units = Int((-scrollCarry / 4).rounded(.towardZero))
            guard units != 0 else { return }
            let clamped = max(-127, min(127, units))
            scrollCarry += Double(clamped * 4)
            link.send(.scroll, arg: Int8(clamped), arg2: 1, reliable: false)   // arg2 1: under the pointer
            if abs(scrollCarry) >= 4 { scheduleScroll() }
        }
    }
}
