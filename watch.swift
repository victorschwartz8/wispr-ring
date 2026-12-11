// Apple Watch link: the helper advertises a small Bluetooth service and the
// WisprWatch app sends it signed one-byte commands.
//
// Packet (26 bytes): cmd(1) arg(1) counter(8, big-endian) mac(16)
//   mac = first 16 bytes of HMAC-SHA256(key, cmd|arg|counter)
//   counter must always increase (the Watch uses milliseconds since 1970),
//   so a recorded packet can't be replayed.
// The key is 32 random bytes made by build.sh, stored in defaults as watchKey (hex)
// and compiled into the Watch app. Without a key, the Watch link stays off.
import Foundation
import CoreBluetooth
import CryptoKit
import AppKit

let watchServiceUUID = CBUUID(string: "8E1F0001-4B7A-4C2E-9D3B-57A1C0DE5E11")
let watchCommandUUID = CBUUID(string: "8E1F0002-4B7A-4C2E-9D3B-57A1C0DE5E11")

enum WatchCommand: UInt8 {
    case toggle = 1        // Wispr hands-free on/off
    case stopAndSend = 2   // stop Wispr, wait for the text to land, then Enter
    case enter = 3
    case escape = 4
    case clear = 5         // Select All + Delete, text fields only
    case scroll = 6        // arg = signed pixels / 4 (positive = up)
    case nextBox = 7       // focus the next Claude message box (arg 1 = previous)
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

// ---- Stop and send: press Enter once Wispr's text has landed in the box ----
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

func stopAndSend() {
    stopSendToken += 1
    let mine = stopSendToken
    let before = focusedValue()
    pressWisprKey()
    guard before != nil else {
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

func scrollPixels(_ px: Int) {
    let signed = flipScroll ? -px : px
    guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                           wheel1: Int32(signed), wheel2: 0, wheel3: 0) else { return }
    // macOS scrolls whatever is under the event's location (and moves the pointer there),
    // so aim at the pane you're typing in. After the first event the pointer is over that
    // pane, and later scrolls leave it alone.
    if let target = claudeScrollTarget() { ev.location = target }
    ev.post(tap: .cghidEventTap)
}

// ---- Bluetooth peripheral ----
final class WatchLink: NSObject, CBPeripheralManagerDelegate {
    let key: SymmetricKey
    var manager: CBPeripheralManager!
    var lastCounter: UInt64 = UInt64(prefs.object(forKey: "watchLastCounter") as? Int64 ?? 0)

    init(key: Data) {
        self.key = SymmetricKey(data: key)
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: .main)
    }

    func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) {
        log("watch link: bluetooth state \(p.state.rawValue)" + (p.state == .unauthorized ? " (allow Bluetooth for WisprRing in Privacy & Security)" : ""))
        guard p.state == .poweredOn else { return }
        let ch = CBMutableCharacteristic(type: watchCommandUUID,
                                         properties: [.write, .writeWithoutResponse],
                                         value: nil, permissions: [.writeable])
        let svc = CBMutableService(type: watchServiceUUID, primary: true)
        svc.characteristics = [ch]
        p.removeAllServices()
        p.add(svc)
    }

    func peripheralManager(_ p: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error { log("watch link: add service failed: \(error)"); return }
        p.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [watchServiceUUID],
                            CBAdvertisementDataLocalNameKey: "WisprRing"])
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
        guard b.count == 26 else { log("watch: bad packet length \(b.count)"); return false }
        let body = Data(b[0..<10])
        let mac = Data(b[10..<26])
        let expect = Data(HMAC<SHA256>.authenticationCode(for: body, using: key)).prefix(16)
        guard mac == expect else { log("watch: rejected packet (bad signature)"); return false }
        let counter = b[2..<10].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard counter > lastCounter else { log("watch: rejected packet (replayed)"); return false }
        lastCounter = counter
        prefs.set(Int64(bitPattern: counter), forKey: "watchLastCounter")
        guard let cmd = WatchCommand(rawValue: b[0]) else { log("watch: unknown command \(b[0])"); return false }
        let arg = Int(Int8(bitPattern: b[1]))
        if cmd != .scroll { log("watch: \(cmd)") }
        switch cmd {
        case .toggle: pressWisprKey()
        case .stopAndSend: stopAndSend()
        case .enter: pressEnter()
        case .escape: pressEscape()
        case .clear: clearText()
        case .scroll: scrollPixels(arg * 4)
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
