// Voice words: an always-on listener, on this Mac only, for three phrases:
//   start phrase  (dictation idle)       → start the dictation app
//   send phrase   (dictation listening)  → stop, remove the phrase from the text, press Enter
//   cancel phrase (dictation listening)  → stop and throw it away (Escape)
//   next phrase   (dictation idle)       → jump to the next Claude message box
//   scroll up / scroll down (dictation idle) → scroll the conversation about a third of a screen
// It uses Apple's on-device speech recognition and the Mac's built-in mic (so AirPods aren't
// held open in call mode). Modes: off, log (only writes "heard ..." to the log), on.
// Nothing it hears is written anywhere except which phrase matched.
import AVFoundation
import Speech
import CoreAudio
import AudioToolbox
import AppKit

enum VoiceMode: String, CaseIterable {
    case off, log, on
    var title: String {
        switch self { case .off: return "Off"; case .log: return "Test (log only)"; case .on: return "On" }
    }
    static var current: VoiceMode { VoiceMode(rawValue: prefs.string(forKey: "voiceWords") ?? "") ?? .off }
}
let voiceNotification = Notification.Name("local.wisprring.voice")

var voiceStartPhrase: String { prefs.string(forKey: "voiceStartPhrase") ?? "dictate" }
var voiceSendPhrase: String { prefs.string(forKey: "voiceSendPhrase") ?? "over and out" }
var voiceNextPhrase: String { prefs.string(forKey: "voiceNextPhrase") ?? "next chat" }
var voiceScrollUpPhrase: String { prefs.string(forKey: "voiceScrollUpPhrase") ?? "scroll up" }
var voiceScrollDownPhrase: String { prefs.string(forKey: "voiceScrollDownPhrase") ?? "scroll down" }
let voiceScrollAmount = setting("voiceScrollPixels", 400)
var voiceCancelPhrase: String { prefs.string(forKey: "voiceCancelPhrase") ?? "abort abort" }
let voicePause = Double(setting("voicePauseMs", 400)) / 1000          // quiet time after the send/cancel phrase
let voiceStartPause = Double(setting("voiceStartPauseMs", 150)) / 1000

func words(_ s: String) -> [String] {
    s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
}

// How many characters at the end of `text` are the spoken phrase (plus the punctuation and
// spaces around it), or nil if the text doesn't end with it.
func trailingPhraseLength(_ text: String, _ phrase: String) -> Int? {
    let ws = words(phrase)
    guard !ws.isEmpty else { return nil }
    let sep = "[\\s,;:.!?\\-]"
    let pattern = sep + "*\\b" + ws.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: sep + "+") + sep + "*$"
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
    let ns = text as NSString
    guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
    return ns.substring(from: m.range.location).count
}

// When the dictation app rewrote the phrase (Granola drops or changes words): how many characters
// at the end are its leftovers. Only counts two or more trailing words that each closely match a
// word of the phrase, including its first word, so a sentence that merely ends in "it" or "now" is left alone. 0 = none.
func trailingLeftoverLength(_ text: String, _ phrase: String) -> Int {
    let p = words(phrase)
    func close(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let x = Array(a), y = Array(b)
        guard abs(x.count - y.count) <= 1, min(x.count, y.count) >= 2 else { return false }
        var d = Array(0...y.count)
        for i in 1...x.count {
            var prev = d[0]; d[0] = i
            for j in 1...y.count {
                let t = d[j]
                d[j] = min(d[j] + 1, d[j - 1] + 1, prev + (x[i - 1] == y[j - 1] ? 0 : 1))
                prev = t
            }
        }
        return d[y.count] <= 1
    }
    guard let re = try? NSRegularExpression(pattern: "[A-Za-z0-9']+") else { return 0 }
    let ns = text as NSString
    let ms = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
    var k = 0
    var hasFirst = false   // the phrase's first word ("send") must be among them
    while k < min(p.count, ms.count) {
        let w = ns.substring(with: ms[ms.count - 1 - k].range).lowercased()
        guard p.contains(where: { close(w, $0) }) else { break }
        if close(w, p[0]) { hasFirst = true }
        k += 1
    }
    guard k >= min(2, p.count), k > 0, hasFirst else { return 0 }
    var start = ms[ms.count - k].range.location
    let seps = CharacterSet(charactersIn: " \t\n,;:.!?-")
    while start > 0, let u = Unicode.Scalar(ns.character(at: start - 1)), seps.contains(u) { start -= 1 }
    return ns.substring(from: start).count
}

func pressBackspace(_ n: Int) {
    let src = CGEventSource(stateID: .hidSystemState)
    for _ in 0..<n {
        CGEvent(keyboardEventSource: src, virtualKey: 51, keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: src, virtualKey: 51, keyDown: false)?.post(tap: .cghidEventTap)
    }
    log("ACTION backspace x\(n)")
}

func builtInMic() -> AudioDeviceID? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    let sys = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return nil }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return nil }
    for id in ids {
        var t = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0; var s = UInt32(4)
        guard AudioObjectGetPropertyData(id, &t, 0, nil, &s, &transport) == noErr,
              transport == kAudioDeviceTransportTypeBuiltIn else { continue }
        var st = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                            mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var ss: UInt32 = 0
        if AudioObjectGetPropertyDataSize(id, &st, 0, nil, &ss) == noErr, ss > 0 { return id }
    }
    return nil
}

final class VoiceWords {
    static let shared = VoiceWords()
    private var engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?   // guarded by lock (the audio thread appends)
    private var task: SFSpeechRecognitionTask?
    private var running = false
    private var generation = 0
    private var pending: DispatchWorkItem?
    private var restartTimer: Timer?
    private var lastFire = Date.distantPast
    // Debug (defaults write local.wisprring voiceDebug -int 1): every 2 s log the mic level and
    // how many words the current transcript has. Never the words themselves.
    private var level: Float = 0          // written on the audio thread, read on main; a rough number is fine
    private var buffers = 0
    private var wordCount = 0
    private var debugTimer: Timer?
    // Watchdog: the mic feed can stall (after sleep or a device change) while the engine still
    // says it's running. If no audio arrives for a few seconds, restart the listener.
    private var lastBuffer = Date()       // written on the audio thread; a rough time is fine
    private var watchdog: Timer?
    // Back off when the mic keeps failing (asleep, lid closed, Bluetooth cycling):
    // 5 s, 10 s, 20 s ... up to 5 min between restarts. Hammering it once froze the helper.
    private var stallRestarts = 0
    private var lastStallRestart = Date.distantPast

    func setUp() {
        DistributedNotificationCenter.default().addObserver(forName: voiceNotification, object: nil, queue: .main) { [weak self] n in
            if let m = (n.object as? String).flatMap(VoiceMode.init) { self?.setMode(m) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            log("voice: Mac woke, restarting the listener")
            self.stop(); self.apply()
        }
        apply()
    }

    func setMode(_ m: VoiceMode) {
        prefs.set(m.rawValue, forKey: "voiceWords")
        log("voice words: \(m.rawValue)")
        apply()
    }

    private func apply() {
        guard VoiceMode.current != .off else { stop(); return }
        guard !running else { return }
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized else { log("voice: speech recognition not allowed (status \(status.rawValue))"); return }
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    DispatchQueue.main.async {
                        guard ok else { log("voice: microphone not allowed"); return }
                        self.start()
                    }
                }
            }
        }
    }

    private func start() {
        guard VoiceMode.current != .off, !running else { return }
        guard let recognizer, recognizer.isAvailable else { log("voice: speech recognizer unavailable"); return }
        guard recognizer.supportsOnDeviceRecognition else { log("voice: on-device recognition unavailable; not starting"); return }
        engine = AVAudioEngine()
        let input = engine.inputNode
        if let dev = builtInMic(), let unit = input.audioUnit {
            var id = dev
            let err = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                           &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if err != noErr { log("voice: couldn't pick the built-in mic (\(err)); using the default input") }
        }
        // Plain listening is the default: it hears the room fine while Granola dictates, and
        // leaves Granola's level meter alone. (Granola's echo cancellation does remove sound the
        // Mac itself plays, so a `say` self-test fails while Granola listens.) Optional:
        // voiceProcessing 1 = our own voice processing, 2 = enabled but bypassed; both flatten
        // Granola's meter.
        if setting("voiceProcessing", 0) != 0 {
            do { try input.setVoiceProcessingEnabled(true) } catch { log("voice: voice processing unavailable: \(error.localizedDescription)") }
            // 2 = keep it enabled (so Granola shares the mic) but skip the processing on our side.
            if setting("voiceProcessing", 0) == 2 { input.isVoiceProcessingBypassed = true }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { log("voice: no usable mic input"); return }
        log("voice: mic format \(format.channelCount) ch, \(Int(format.sampleRate)) Hz")
        // The recognizer wants plain mono; the mic can hand over several channels (9 with voice processing).
        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false)!
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
            guard let self else { return }
            var out = buf
            if format.channelCount != 1, let src = buf.floatChannelData?[0],
               let m = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buf.frameLength), let dst = m.floatChannelData?[0] {
                m.frameLength = buf.frameLength
                dst.update(from: src, count: Int(buf.frameLength))   // channel 0 is the processed voice
                out = m
            }
            self.lock.lock(); self.request?.append(out); self.lock.unlock()
            if let ch = out.floatChannelData?[0], out.frameLength > 0 {
                var sum: Float = 0
                for i in 0..<Int(out.frameLength) { sum += ch[i] * ch[i] }
                self.level = max(self.level, (sum / Float(out.frameLength)).squareRoot())
                self.buffers += 1
            }
            self.lastBuffer = Date()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(configChanged),
                                               name: .AVAudioEngineConfigurationChange, object: engine)
        do { engine.prepare(); try engine.start() } catch {
            log("voice: mic failed to start: \(error.localizedDescription)")
            input.removeTap(onBus: 0); return
        }
        running = true
        lastBuffer = Date()
        newTask()
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, self.running else { return }
            let quiet = Date().timeIntervalSince(self.lastBuffer)
            if quiet < 3 && Date().timeIntervalSince(self.lastStallRestart) > 30 { self.stallRestarts = 0 }   // healthy again
            guard quiet > 5 else { return }
            let wait = min(300, 5 * pow(2, Double(min(self.stallRestarts, 6))))
            guard Date().timeIntervalSince(self.lastStallRestart) > wait else { return }
            self.stallRestarts += 1
            self.lastStallRestart = Date()
            log("voice: no audio for \(Int(quiet)) s, restarting the listener (next try in \(Int(min(300, wait * 2))) s if it stays quiet)")
            self.stop(); self.apply()
        }
        debugTimer?.invalidate()
        debugTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, prefs.bool(forKey: "voiceDebug") else { return }
            log(String(format: "voice debug: level %.4f, buffers %d, words %d, engine %@, dictation %@", self.level, self.buffers,
                       self.wordCount, self.engine.isRunning ? "running" : "STOPPED", dictationIsListening() ? "listening" : "idle"))
            self.level = 0; self.buffers = 0
        }
        log("voice: listening (\(VoiceMode.current.rawValue)) for \"\(voiceStartPhrase)\" / \"\(voiceSendPhrase)\" / \"\(voiceCancelPhrase)\" / \"\(voiceNextPhrase)\" / \"\(voiceScrollUpPhrase)\" / \"\(voiceScrollDownPhrase)\"")
    }

    // Fires for our own mic choice too, so only restart if the engine actually stopped,
    // and wait a moment so a burst of changes (AirPods connecting) restarts it once.
    private var restartPending = false
    @objc private func configChanged() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard self.running, !self.engine.isRunning, !self.restartPending else { return }
            self.restartPending = true
            log("voice: audio devices changed, restarting the listener")
            self.stop(); self.apply()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.restartPending = false }
        }
    }

    private func stop() {
        guard running else { return }
        running = false
        generation += 1
        restartTimer?.invalidate(); pending?.cancel(); debugTimer?.invalidate(); watchdog?.invalidate()
        task?.cancel(); task = nil
        lock.lock(); request?.endAudio(); request = nil; lock.unlock()
        NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: engine)
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        log("voice: stopped")
    }

    // A fresh recognition task: after each match (so it can't match twice) and every 50 s
    // (so the transcript stays short).
    private func newTask() {
        guard running, let recognizer else { return }
        task?.cancel()
        pending?.cancel(); pending = nil
        generation += 1
        let gen = generation
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        req.contextualStrings = [voiceStartPhrase, voiceSendPhrase, voiceCancelPhrase, voiceNextPhrase, voiceScrollUpPhrase, voiceScrollDownPhrase]
        lock.lock(); request?.endAudio(); request = req; lock.unlock()
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let done = error != nil || result?.isFinal == true
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                if let text { self.heard(text, gen) }
                if done {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if gen == self.generation { self.newTask() } }
                }
            }
        }
        restartTimer?.invalidate()
        restartTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in self?.newTask() }
    }

    private func heard(_ text: String, _ gen: Int) {
        pending?.cancel(); pending = nil
        let w = words(text)
        wordCount = w.count
        let listening = dictationIsListening()
        let options: [(String, String)] = listening ? [("send", voiceSendPhrase), ("cancel", voiceCancelPhrase)]
                                                    : [("start", voiceStartPhrase), ("next", voiceNextPhrase),
                                                       ("scrollUp", voiceScrollUpPhrase), ("scrollDown", voiceScrollDownPhrase)]
        guard let (kind, phrase) = options.first(where: { let p = words($0.1); return !p.isEmpty && w.suffix(p.count) == ArraySlice(p) })
        else { return }
        let item = DispatchWorkItem { [weak self] in self?.fire(kind, phrase, gen) }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (kind == "start" ? voiceStartPause : voicePause), execute: item)
    }

    private func fire(_ kind: String, _ phrase: String, _ gen: Int) {
        guard gen == generation, Date().timeIntervalSince(lastFire) > 1.5 else { return }
        lastFire = Date()
        let listening = dictationIsListening()
        defer { newTask() }
        if VoiceMode.current == .log {
            log("voice: heard \(kind) phrase (test mode, did nothing; dictation \(listening ? "listening" : "idle"))")
            NSSound(named: "Pop")?.play()
            return
        }
        log("voice: \(kind)")
        NSSound(named: "Tink")?.play()
        switch kind {
        case "start": if !listening { pressDictationKey() }
        case "send": if listening { stopAndSend(trim: phrase) }
        case "cancel": if listening { pressEscape() }
        case "next":
            guard !listening else { break }
            nextClaudeBox(back: false)
            // Put the pointer over that box's conversation, so the trackpad scrolls it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                guard let p = claudeScrollTarget() else { return }
                CGWarpMouseCursorPosition(p)
                CGAssociateMouseAndMouseCursorPosition(1)
            }
        case "scrollUp", "scrollDown":
            guard !listening else { break }
            // Smooth, in small steps, aimed at the conversation of the box you're in (like the Crown).
            let steps = 12, step = voiceScrollAmount / steps * (kind == "scrollUp" ? 1 : -1)
            for i in 0..<steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.012) { scrollPixels(step) }
            }
        default: break
        }
    }
}
