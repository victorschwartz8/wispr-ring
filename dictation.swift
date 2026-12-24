// Which dictation app the Watch and ring control: Wispr Flow or Granola.
// Switch from the menu bar icon, or with: WisprRing --use granola   (or wispr)
// Each app has its own hands-free shortcut, so both can stay installed and set up.
import AppKit

enum DictationApp: String, CaseIterable {
    case wispr, granola

    var title: String { self == .wispr ? "Wispr Flow" : "Granola" }
    /// Processes inside this bundle hold the mic while the app is dictating.
    /// (Granola also holds it while recording a meeting, so the Watch shows Listening then too.)
    var bundlePath: String { self == .wispr ? "/Wispr Flow.app/" : "/Granola.app/" }
    // macOS key codes: 79 = F18, 5 = G. Modifiers add up: 1 control, 2 option, 4 command, 8 shift.
    var keyCode: CGKeyCode { CGKeyCode(setting("\(rawValue)KeyCode", self == .wispr ? 79 : 5)) }
    var modifiers: Int { setting("\(rawValue)Modifiers", self == .wispr ? 7 : 3) }

    static var current: DictationApp { DictationApp(rawValue: prefs.string(forKey: "dictationApp") ?? "") ?? .wispr }
}

let useNotification = Notification.Name("local.wisprring.use")

final class DictationMenu: NSObject, NSMenuDelegate {
    static let shared = DictationMenu()
    private var item: NSStatusItem!

    func setUp() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = NSImage(systemSymbolName: "applewatch", accessibilityDescription: "WisprRing")
        icon?.isTemplate = true
        item.button?.image = icon
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        DistributedNotificationCenter.default().addObserver(forName: useNotification, object: nil, queue: .main) { [weak self] n in
            if let app = (n.object as? String).flatMap(DictationApp.init) { self?.use(app) }
        }
        showCurrent()
        log("dictation app: \(DictationApp.current.title)")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let header = NSMenuItem(title: "Watch controls", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for app in DictationApp.allCases {
            let i = NSMenuItem(title: app.title, action: #selector(choose(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = app.rawValue
            i.state = app == .current ? .on : .off
            menu.addItem(i)
        }
        menu.addItem(.separator())
        let voice = NSMenuItem(title: "Voice words", action: nil, keyEquivalent: "")
        voice.isEnabled = false
        menu.addItem(voice)
        for m in VoiceMode.allCases {
            let i = NSMenuItem(title: m.title, action: #selector(chooseVoice(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = m.rawValue
            i.state = m == .current ? .on : .off
            menu.addItem(i)
        }
        let hint = NSMenuItem(title: "Say \u{201C}\(voiceStartPhrase)\u{201D}, \u{201C}\(voiceSendPhrase)\u{201D}, \u{201C}\(voiceCancelPhrase)\u{201D} or \u{201C}\(voiceNextPhrase)\u{201D}",
                              action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        let hint2 = NSMenuItem(title: "and \u{201C}\(voiceScrollUpPhrase)\u{201D} / \u{201C}\(voiceScrollDownPhrase)\u{201D}",
                               action: nil, keyEquivalent: "")
        hint2.isEnabled = false
        menu.addItem(hint2)
    }

    @objc private func chooseVoice(_ sender: NSMenuItem) {
        if let m = (sender.representedObject as? String).flatMap(VoiceMode.init) { VoiceWords.shared.setMode(m) }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        if let app = (sender.representedObject as? String).flatMap(DictationApp.init) { use(app) }
    }

    private func use(_ app: DictationApp) {
        guard app != .current else { return }
        stopSendToken += 1                             // drop a send still waiting on the old app
        if dictationIsListening() { pressDictationKey() }   // don't leave the old app listening
        prefs.set(app.rawValue, forKey: "dictationApp")
        showCurrent()
        log("dictation app: \(app.title)")
    }

    private func showCurrent() { item.button?.toolTip = "WisprRing: controlling \(DictationApp.current.title)" }
}
