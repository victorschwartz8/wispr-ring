// Apple Watch link: the helper advertises a small Bluetooth service and the
// WisprWatch app sends it signed one-byte commands.
//
// Packet (27 bytes): cmd(1) arg(1) arg2(1) counter(8, big-endian) mac(16)
//   mac = first 16 bytes of HMAC-SHA256(key, cmd|arg|arg2|counter)
//   (Older Watch builds send 26 bytes, without arg2.)
//   counter must always increase (the Watch uses milliseconds since 1970),
//   so a recorded packet can't be replayed.
// The key is 32 random bytes made by build.sh, stored in defaults as watchKey (hex)
// and compiled into the Watch app. Without a key, the Watch link stays off.
import Foundation
import CoreBluetooth
import CryptoKit
import AppKit
import CoreAudio

let watchServiceUUID = CBUUID(string: "8E1F0001-4B7A-4C2E-9D3B-57A1C0DE5E11")
let watchCommandUUID = CBUUID(string: "8E1F0002-4B7A-4C2E-9D3B-57A1C0DE5E11")
let watchStatusUUID = CBUUID(string: "8E1F0003-4B7A-4C2E-9D3B-57A1C0DE5E11")   // 1 byte: 1 = dictation app listening

// ---- Real status: the dictation app is listening while one of its processes holds the mic ----
// (Wispr's helper grabs the mic ~0.3 s after the hotkey and lets go ~0.15 s after stopping.
// Siri's "Hey Siri" listener also holds the mic all the time, so look only at the chosen app's processes.)
func dictationIsListening() -> Bool {
    let bundle = DictationApp.current.bundlePath
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    let sys = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
    var objs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &objs) == noErr else { return false }
    for o in objs {
        var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var input: UInt32 = 0; var s = UInt32(4)
        guard AudioObjectGetPropertyData(o, &a, 0, nil, &s, &input) == noErr, input != 0 else { continue }
        var pid: pid_t = 0; s = UInt32(MemoryLayout<pid_t>.size)
        a.mSelector = kAudioProcessPropertyPID
        guard AudioObjectGetPropertyData(o, &a, 0, nil, &s, &pid) == noErr else { continue }
        var buf = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0, String(cString: buf).contains(bundle) { return true }
    }
    return false
}

enum WatchCommand: UInt8 {
    case toggle = 1        // hands-free dictation on/off
    case stopAndSend = 2   // stop dictating, wait for the text to land, then Enter
    case enter = 3
    case escape = 4
    case clear = 5         // Select All + Delete, text fields only
    case scroll = 6        // arg = signed pixels / 4 (positive = up)
    case nextBox = 7       // focus the next Claude message box (arg 1 = previous)
    case move = 8          // trackpad: move the pointer by arg, arg2 pixels
    case click = 9         // trackpad: arg 0 = click, 1 = right-click, 2 = second click of a double-click
    case button = 10       // trackpad: arg 1 = press the button (start a drag), 0 = let go
}

// ---- Trackpad mode: the Watch screen moves the Mac's pointer ----
var mouseHeld = false
var lastTrackpadPacket = Date()

func pointerLocation() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

// Keep the pointer on a screen: inside one already, or pulled to the nearest edge of the closest.
func onScreen(_ p: CGPoint) -> CGPoint {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    let frames = ids.prefix(Int(n)).map { CGDisplayBounds($0) }
    if frames.isEmpty || frames.contains(where: { $0.contains(p) }) { return p }
    func clamp(_ r: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, r.minX), r.maxX - 1), y: min(max(p.y, r.minY), r.maxY - 1))
    }
    return frames.map(clamp).min { hypot($0.x - p.x, $0.y - p.y) < hypot($1.x - p.x, $1.y - p.y) }!
}

func movePointer(dx: Int, dy: Int) {
    let from = pointerLocation()
    let to = onScreen(CGPoint(x: from.x + CGFloat(dx), y: from.y + CGFloat(dy)))
    CGEvent(mouseEventSource: nil, mouseType: mouseHeld ? .leftMouseDragged : .mouseMoved,
            mouseCursorPosition: to, mouseButton: .left)?.post(tap: .cghidEventTap)
}

func clickPointer(_ kind: Int) {
    let p = pointerLocation()
    let right = kind == 1
    for type: CGEventType in right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p,
                        mouseButton: right ? .right : .left)
        e?.setIntegerValueField(.mouseEventClickState, value: kind == 2 ? 2 : 1)
        e?.post(tap: .cghidEventTap)
    }
}

func setButton(down: Bool) {
    guard down != mouseHeld else { return }
    mouseHeld = down
    CGEvent(mouseEventSource: nil, mouseType: down ? .leftMouseDown : .leftMouseUp,
            mouseCursorPosition: pointerLocation(), mouseButton: .left)?.post(tap: .cghidEventTap)
    if down { checkStuckButton() }
}

// If the Watch goes quiet in the middle of a drag (link lost, app closed), let go after 20 s
// so the Mac isn't left with the button held down.
func checkStuckButton() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
        guard mouseHeld else { return }
        if Date().timeIntervalSince(lastTrackpadPacket) > 20 { log("trackpad: no word from the Watch, letting go"); setButton(down: false) }
        else { checkStuckButton() }
    }
}

func hexToData(_ hex: String) -> Data? {
    let s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    guard s.count % 2 == 0 else { return nil }
    var d = Data(); var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
        d.append(b); i = j
    }
    return d
}

// ---- Stop and send: press Enter once the dictated text has landed in the box ----
func focusedValue() -> String? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &v) == .success,
          let v else {
        if let app = NSWorkspace.shared.frontmostApplication {
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            var f: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f {
                var val: CFTypeRef?
                AXUIElementCopyAttributeValue(f as! AXUIElement, kAXValueAttribute as CFString, &val)
                return val as? String
            }
        }
        return nil
    }
    var val: CFTypeRef?
    AXUIElementCopyAttributeValue(v as! AXUIElement, kAXValueAttribute as CFString, &val)
    return val as? String
}

let stopSendTimeout = Double(setting("stopSendTimeoutMs", 8000)) / 1000   // give up if nothing lands
let stopSendSettle = Double(setting("stopSendSettleMs", 350)) / 1000      // text must stop changing this long
let stopSendBlind = Double(setting("stopSendBlindMs", 2000)) / 1000       // wait used when the box can't be read
var stopSendToken = 0

// trim: a spoken send phrase to delete from the end of the text before pressing Enter.
func stopAndSend(trim: String? = nil) {
    stopSendToken += 1
    let mine = stopSendToken
    let before = focusedValue()
    pressDictationKey()
    guard before != nil else {
        if trim != nil { log("stop+send: can't read the text box, so can't remove the send phrase; not sending"); NSSound.beep(); return }
        log("stop+send: can't read the text box, sending after \(stopSendBlind)s")
        DispatchQueue.main.asyncAfter(deadline: .now() + stopSendBlind) {
            if stopSendToken == mine { pressEnter() }
        }
        return
    }
    let started = Date()
    var last = before
    var lastChange: Date? = nil
    func poll() {
        guard stopSendToken == mine else { return }
        let now = focusedValue()
        if now != last { last = now; lastChange = Date() }
        if let lc = lastChange, Date().timeIntervalSince(lc) >= stopSendSettle {
            log("stop+send: text landed after \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
            if let trim {
                // We heard the phrase, so send even if the dictation app changed or dropped it.
                let text = last ?? ""
                var n = trailingPhraseLength(text, trim) ?? 0
                if n == 0 { n = trailingLeftoverLength(text, trim); log("stop+send: phrase not at the end as said; removing \(n) leftover characters") }
                if n > 0 { pressBackspace(n) }
                DispatchQueue.main.asyncAfter(deadline: .now() + (n > 0 ? 0.08 : 0)) { if stopSendToken == mine { pressEnter() } }
                return
            }
            pressEnter(); return
        }
        if Date().timeIntervalSince(started) > stopSendTimeout {
            log("stop+send: no text arrived, not sending"); NSSound.beep(); return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
}

// ---- Next box: hop between the message boxes of all Claude windows (split view included) ----
let claudeBundleID = "com.anthropic.claudefordesktop"

func axAttr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
    var r: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, a as CFString, &r) == .success ? r : nil
}

func axPoint(_ e: AXUIElement) -> CGPoint {
    var p = CGPoint.zero
    if let v = axAttr(e, kAXPositionAttribute as String), CFGetTypeID(v) == AXValueGetTypeID() {
        AXValueGetValue(v as! AXValue, .cgPoint, &p)
    }
    return p
}

func isClaudeMessageBox(_ e: AXUIElement) -> Bool {
    if let classes = axAttr(e, "AXDOMClassList") as? [String], classes.contains("ProseMirror") { return true }
    let label = ((axAttr(e, kAXDescriptionAttribute as String) as? String) ?? "").lowercased()
    return label == "prompt" || label.contains("prompt to claude") || label.contains("reply to claude")
}

func nextClaudeBox(back: Bool) {
    guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == claudeBundleID }) else {
        log("next box: Claude isn't running"); NSSound.beep(); return
    }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    var boxes: [(el: AXUIElement, win: AXUIElement)] = []
    func walk(_ e: AXUIElement, _ win: AXUIElement, _ depth: Int) {
        guard depth < 45 else { return }
        // Every Claude message box (Code's "Prompt", Chat's "Write your prompt/reply to Claude")
        // is the same rich-text editor underneath, so match that rather than the label.
        if (axAttr(e, kAXRoleAttribute as String) as? String) == "AXTextArea",
           isClaudeMessageBox(e) {
            boxes.append((e, win)); return
        }
        for k in (axAttr(e, kAXChildrenAttribute as String) as? [AXUIElement]) ?? [] { walk(k, win, depth + 1) }
    }
    for w in (axAttr(appEl, kAXWindowsAttribute as String) as? [AXUIElement]) ?? [] {
        if (axAttr(w, kAXMinimizedAttribute as String) as? Bool) == true { continue }
        walk(w, w, 0)
    }
    guard !boxes.isEmpty else { log("next box: no Claude message boxes found"); NSSound.beep(); return }
    // Screen order (left to right, then top to bottom) stays the same when windows are raised.
    boxes.sort { let a = axPoint($0.el), b = axPoint($1.el); return a.x != b.x ? a.x < b.x : a.y < b.y }
    var current: Int? = nil
    if let f = axAttr(appEl, kAXFocusedUIElementAttribute as String) {
        current = boxes.firstIndex { CFEqual($0.el, f) }
    }
    let target: Int
    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != claudeBundleID {
        target = current ?? 0                       // first, just come back to Claude
    } else if let c = current {
        target = (c + (back ? boxes.count - 1 : 1)) % boxes.count
    } else {
        target = 0
    }
    let t = boxes[target]
    app.activate()
    AXUIElementPerformAction(t.win, kAXRaiseAction as CFString)
    AXUIElementSetAttributeValue(t.win, kAXMainAttribute as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(t.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    log("ACTION next box -> \(target + 1) of \(boxes.count)")
}

// Where a Crown scroll should land: the conversation above the focused Claude message box,
// if Claude is in front and you're typing in one of its boxes. nil = scroll under the pointer.
func claudeScrollTarget() -> CGPoint? {
    guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == claudeBundleID else { return nil }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    guard let f = axAttr(appEl, kAXFocusedUIElementAttribute as String),
          CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
    let box = f as! AXUIElement
    guard (axAttr(box, kAXRoleAttribute as String) as? String) == "AXTextArea", isClaudeMessageBox(box) else { return nil }
    var size = CGSize.zero
    if let v = axAttr(box, kAXSizeAttribute as String), CFGetTypeID(v) == AXValueGetTypeID() {
        AXValueGetValue(v as! AXValue, .cgSize, &size)
    }
    let origin = axPoint(box)
    guard size.width > 0 else { return nil }
    // The pointer is already over this pane's conversation: leave it where it is.
    if let here = CGEvent(source: nil)?.location,
       here.x >= origin.x, here.x <= origin.x + size.width, here.y < origin.y { return nil }
    return CGPoint(x: origin.x + size.width / 2, y: max(0, origin.y - 200))
}

func scrollPixels(_ px: Int, underPointer: Bool = false) {
    let signed = flipScroll ? -px : px
    guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                           wheel1: Int32(signed), wheel2: 0, wheel3: 0) else { return }
    // macOS scrolls whatever is under the event's location (and moves the pointer there),
    // so aim at the pane you're typing in. After the first event the pointer is over that
    // pane, and later scrolls leave it alone.
    if !underPointer, let target = claudeScrollTarget() { ev.location = target }
    ev.post(tap: .cghidEventTap)
}

// ---- Bluetooth peripheral ----
final class WatchLink: NSObject, CBPeripheralManagerDelegate {
    let key: SymmetricKey
    var manager: CBPeripheralManager!
    var lastCounter: UInt64 = UInt64(prefs.object(forKey: "watchLastCounter") as? Int64 ?? 0)
    var statusChar: CBMutableCharacteristic?
    var subscribers = 0
    var listening = false
    var statusTimer: Timer?

    var sawOff = false

    init(key: Data) {
        self.key = SymmetricKey(data: key)
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: .main)
        // After the Mac sleeps, its Bluetooth can come back in a state where the helper still
        // advertises but the Watch can't connect (stuck on "Connecting" until the helper was
        // restarted). So start the Bluetooth side over after every wake.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.restart("Mac woke up") }
        }
    }

    // Throw away the Bluetooth peripheral and make a new one (what restarting the helper did).
    func restart(_ reason: String) {
        log("watch link: starting over (\(reason))")
        if mouseHeld { setButton(down: false) }
        statusTimer?.invalidate(); statusTimer = nil
        subscribers = 0
        sawOff = false
        if manager.state == .poweredOn { manager.stopAdvertising(); manager.removeAllServices() }
        manager.delegate = nil
        manager = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.manager = CBPeripheralManager(delegate: self, queue: .main)
        }
    }

    func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) {
        guard p === manager else { return }
        log("watch link: bluetooth state \(p.state.rawValue)" + (p.state == .unauthorized ? " (allow Bluetooth for WisprRing in Privacy & Security)" : ""))
        guard p.state == .poweredOn else {
            if p.state == .poweredOff || p.state == .resetting { sawOff = true }
            return
        }
        // Bluetooth was off and is back: start over rather than reuse this peripheral.
        if sawOff { restart("bluetooth came back"); return }
        let ch = CBMutableCharacteristic(type: watchCommandUUID,
                                         properties: [.write, .writeWithoutResponse],
                                         value: nil, permissions: [.writeable])
        let svc = CBMutableService(type: watchServiceUUID, primary: true)
        let st = CBMutableCharacteristic(type: watchStatusUUID, properties: [.read, .notify],
                                         value: nil, permissions: [.readable])
        statusChar = st
        svc.characteristics = [ch, st]
        p.removeAllServices()
        p.add(svc)
    }

    func peripheralManager(_ p: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error { log("watch link: add service failed: \(error)"); return }
        p.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [watchServiceUUID],
                            CBAdvertisementDataLocalNameKey: "WisprRing"])
    }

    // Status: checked 4 times a second while a Watch is listening for it, sent only on change.
    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didSubscribeTo ch: CBCharacteristic) {
        subscribers += 1
        // Ask for the fastest link (shorter gaps between Bluetooth exchanges) so the trackpad
        // and Crown feel snappier. The Watch decides; it may not grant it.
        p.setDesiredConnectionLatency(.low, for: central)
        listening = dictationIsListening()
        sendStatus()
        if statusTimer == nil {
            statusTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.pollStatus() }
        }
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom ch: CBCharacteristic) {
        subscribers = max(0, subscribers - 1)
        if subscribers == 0 { statusTimer?.invalidate(); statusTimer = nil }
    }

    func peripheralManager(_ p: CBPeripheralManager, didReceiveRead r: CBATTRequest) {
        r.value = Data([dictationIsListening() ? 1 : 0])
        p.respond(to: r, withResult: .success)
    }

    func peripheralManagerIsReady(toUpdateSubscribers p: CBPeripheralManager) { sendStatus() }

    func pollStatus() {
        let now = dictationIsListening()
        guard now != listening else { return }
        listening = now
        log("dictation status: \(now ? "listening" : "stopped")")
        sendStatus()
    }

    func sendStatus() {
        guard let st = statusChar else { return }
        _ = manager.updateValue(Data([listening ? 1 : 0]), for: st, onSubscribedCentrals: nil)
    }

    func peripheralManagerDidStartAdvertising(_ p: CBPeripheralManager, error: Error?) {
        log(error == nil ? "watch link: advertising" : "watch link: advertising failed: \(error!)")
    }

    func peripheralManager(_ p: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        // Act first, then confirm: the Watch only uses the answer to spot commands that failed.
        var ok = true
        for r in requests {
            if let v = r.value { ok = handle(v) && ok } else { ok = false }
        }
        if let first = requests.first { p.respond(to: first, withResult: ok ? .success : .unlikelyError) }
    }

    @discardableResult
    func handle(_ d: Data) -> Bool {
        let b = [UInt8](d)
        guard b.count == 26 || b.count == 27 else { log("watch: bad packet length \(b.count)"); return false }
        let n = b.count - 16   // body length: 10, or 11 with arg2
        let body = Data(b[0..<n])
        let mac = Data(b[n..<b.count])
        let expect = Data(HMAC<SHA256>.authenticationCode(for: body, using: key)).prefix(16)
        guard mac == expect else { log("watch: rejected packet (bad signature)"); return false }
        let counter = b[(n - 8)..<n].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard counter > lastCounter else { log("watch: rejected packet (replayed)"); return false }
        lastCounter = counter
        prefs.set(Int64(bitPattern: counter), forKey: "watchLastCounter")
        guard let cmd = WatchCommand(rawValue: b[0]) else { log("watch: unknown command \(b[0])"); return false }
        let arg = Int(Int8(bitPattern: b[1]))
        let arg2 = n == 11 ? Int(Int8(bitPattern: b[2])) : 0
        if cmd != .scroll && cmd != .move { log("watch: \(cmd)" + (cmd == .click || cmd == .button ? " \(arg)" : "")) }
        lastTrackpadPacket = Date()
        switch cmd {
        case .toggle: pressDictationKey()
        case .stopAndSend: stopAndSend()
        case .enter: pressEnter()
        case .escape: pressEscape()
        case .clear: clearText()
        case .scroll: scrollPixels(arg * 4, underPointer: arg2 == 1)
        case .move: movePointer(dx: arg, dy: arg2)
        case .click: clickPointer(arg)
        case .button: setButton(down: arg == 1)
        case .nextBox: nextClaudeBox(back: arg == 1)
        }
        return true
    }
}

var watchLink: WatchLink? = nil
func startWatchLink() {
    guard let hex = prefs.string(forKey: "watchKey"), let key = hexToData(hex), key.count == 32 else {
        log("watch link: off (no watchKey set)"); return
    }
    watchLink = WatchLink(key: key)
}
