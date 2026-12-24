# WisprRing

Turns a cheap Bluetooth "TikTok scrolling ring" into a remote for
[Wispr Flow](https://wisprflow.ai) dictation on a Mac: start and stop dictating,
send, cancel, clear, and scroll, all from your finger.

Built for the **FiKavi F3** ring (Bluetooth name "F3"). Keep its side switch on **C**.

| Ring | Does |
|---|---|
| Middle, press | Wispr hands-free on/off (sends Control+Option+W) |
| Middle, double press | Enter, to send the message |
| Next, press | scroll up |
| Previous, press | scroll down |
| Hold next | Escape, which cancels Wispr while it's listening (once per hold) |
| Hold previous | Select All + Delete. Only in a text field, and beeps anywhere else. ⌘Z undoes |

Hold the ring upright with the USB-C port at the bottom: next is on top, previous
at the bottom. One-page quick reference: [`ring-guide.pdf`](ring-guide.pdf)
(also as a web page, [`ring-guide.html`](ring-guide.html)).

## How it works

The ring isn't a keyboard, so key remappers like Karabiner-Elements can't use most
of it. In C mode it pretends to be a touchscreen and a media remote:

- the middle button sends Volume Up or Volume Down (it alternates)
- next and previous send fake horizontal swipes
- a double press of middle sends a fake double tap
- holding next or previous sends a repeating two-finger pinch (in or out)

`WisprRing.app` is a small background app (one Swift file, [`main.swift`](main.swift))
that reads those reports straight from the ring, takes the ring exclusively so the
volume key and fake touches never reach macOS, and sends the keys and scrolls above.

## Install

You need macOS 13 or later and the Xcode command line tools (`xcode-select --install`).

1. Pair the ring with the Mac in System Settings → Bluetooth. Turn Bluetooth off on
   your phone first, or the ring keeps reconnecting to it.
2. Optional, but recommended: sign with your own Apple Development certificate so
   macOS remembers the app's permissions when you rebuild. See the top of
   [`build.sh`](build.sh).
3. Run:
   ```bash
   ./install.sh
   ```
   This builds `~/Applications/WisprRing.app` and starts it now and at every login.
4. In System Settings → Privacy & Security, switch **WisprRing** on under both
   **Input Monitoring** and **Accessibility**. If it isn't listed, click **+**, press
   ⌘⇧G and enter `~/Applications/WisprRing.app`. Then restart it:
   ```bash
   launchctl kickstart -k gui/$(id -u)/local.wisprring
   ```
5. In Wispr Flow's settings, set the **hands-free** shortcut by typing
   **Control+Option+W on your keyboard**. Wispr's recorder is too slow to catch the
   ring's combo, but the ring triggers it fine once it's set.

**Using Granola instead of Wispr Flow:** in Granola → Settings → Voice typing → Keyboard
shortcuts, set **Hands-free** to **Control+Option+G**. Then click the Watch icon in the Mac's
menu bar and choose **Granola**. Pick **Wispr Flow** there to go back; it applies right away,
with no restart. Each app keeps its own shortcut, so both can stay set up. From a script:
`~/Applications/WisprRing.app/Contents/MacOS/WisprRing --use granola` (or `wispr`).
Granola also uses the mic to record meetings, so the Watch shows "Listening" during one.

If you use Karabiner-Elements, set the F3 ring to ignored in its Devices settings,
or Karabiner will hold the ring and WisprRing can't read it.

## Apple Watch remote (WisprWatch)

An optional Watch app that does the same job with one big button. Your voice still
goes through the Mac's microphone; the Watch only sends tiny signed commands over
Bluetooth to the helper.

| | While Wispr is listening | After it's typed, or idle |
|---|---|---|
| Tap | Stop, type it out | Start talking |
| Swipe right | Stop and send (waits for the text, then Enter) | Send (Enter) |
| Swipe left | Cancel (Escape) | Clear the box (⌘A + Delete) |
| Swipe up | Next Claude message box | Next Claude message box |
| Swipe down | Trackpad mode | Trackpad mode |
| Turn the Crown | Scroll | Scroll |
| Double tap (pinch, Series 9 and later) | Stop and send | Start talking |

In Claude, the Crown scrolls the conversation of the box you're typing in (the pointer
moves over that pane once), not whatever is under the pointer.

**Trackpad mode** (swipe down): the whole screen moves the Mac's pointer.

| Gesture | Does |
|---|---|
| Slide | Move the pointer (faster slides go farther) |
| Tap / two taps | Click / double-click, wherever the pointer is |
| Hold until the tick, then slide | Drag; lift to drop |
| Hold until the tick, then lift | Right-click |
| Turn the Crown | Scroll under the pointer |
| Done, or 10 s untouched | Back to the remote (Wispr keeps listening if it was) |

Setup:

1. `./build.sh` makes a random key in `.watch-key` (never committed), gives it to the
   helper and writes `watch/WisprWatch/Secret.swift` for the Watch app. Allow
   **Bluetooth** for WisprRing when macOS asks.
2. `cd watch && cp Local.xcconfig.example Local.xcconfig`, fill in your team ID and a
   bundle ID, then `xcodegen` (`brew install xcodegen`) and open `WisprWatch.xcodeproj`.
3. Run it on your Watch. With Xcode 27: turn on Developer Mode on the iPhone and
   connect it to the Mac, open **Product → Destination → Manage Devices** (Device Hub),
   click **+ → Pair Nearby Device…** and leave that window open. The Watch's
   **Settings → Privacy & Security → Developer Mode** switch appears only then. Turn it
   on, accept the pairing, then run the **WisprWatch Watch App** scheme on the Watch.
   Keep the Watch on your wrist meanwhile: with Wrist Detection on, it locks as soon as
   you take it off, and a locked Watch is hidden from the Mac.
   Older Watches (Series 5 and earlier on watchOS 10) may never show up in newer
   Xcode versions; install through TestFlight instead: archive the `WisprWatch` scheme
   for "Any iOS Device" (the project wraps the Watch app in an empty iOS container,
   which App Store Connect requires), upload it, add yourself to an internal TestFlight
   group, then install from the TestFlight app on the iPhone.
4. On the iPhone's Watch app → General → Return to Clock, choose **After 2 minutes** and
   turn on **Return to App** for WisprWatch. The app keeps itself in front after you use
   it: 2 minutes after a one-off use, a minute longer for each use in the last 15 minutes,
   up to 10. After that, the watch face comes back as usual.
5. Optional: add the **WisprWatch** complication (a yellow mic) to your watch face, or to
   the Smart Stack's complications widget, for a one-tap way back to the remote.

Stop-and-send timing can be tuned with `stopSendSettleMs` (default 350),
`stopSendTimeoutMs` (8000) and `stopSendBlindMs` (2000, used when the text box can't
be read).

## Voice words (hands-free start and send)

The helper can listen all the time for a few phrases, using Apple's on-device speech
recognition and the Mac's built-in mic (so AirPods aren't held open). Nothing it hears
leaves the Mac or is written down, except which phrase matched.

| Say | When | It does |
|---|---|---|
| "dictate" | dictation is off | starts Wispr or Granola |
| "…over and out" | at the end, while dictating | stops, removes the phrase from the text, presses Enter |
| "…abort abort" | at the end, while dictating | stops and throws it away (Escape) |
| "next chat" | dictation is off | jumps to the next Claude message box (like swiping up) |
| "scroll up" / "scroll down" | dictation is off | scrolls the conversation about a third of a screen |

Choose **Off**, **Test (log only)** or **On** under Voice words in the menu bar Watch icon,
or run `~/Applications/WisprRing.app/Contents/MacOS/WisprRing --voice off|log|on`.
Test mode only plays a pop and writes `voice: heard … phrase` to the log, so you can see
how often it would fire by mistake before letting it press keys. The first time, allow
the microphone and speech recognition when macOS asks. The orange mic dot stays on while
it's listening. The send phrase only fires after a short pause, and only if the text box
can be read. If the dictation app rewrote or dropped the phrase, it removes what's left
of it (only when its first word, "over", or something close is there) and sends anyway.

## Files

- App: `~/Applications/WisprRing.app`
- Starts at login: `~/Library/LaunchAgents/local.wisprring.plist` (restarts if it stops)
- Log: `~/Library/Logs/WisprRing.log` (every gesture and action is written here)

## Tuning (no rebuild)

```bash
defaults write local.wisprring scrollPixels -int 500   # scroll distance per press (default 360)
defaults write local.wisprring flipScroll -int 1       # reverse scroll direction
defaults write local.wisprring swapHolds -int 1        # swap the two holds (Escape <-> clear)
defaults write local.wisprring clearOnlyInText -int 0  # let clear run outside text fields (risky)
defaults write local.wisprring wisprKeyCode -int 13    # Wispr key's macOS key code (13 = W)
defaults write local.wisprring wisprModifiers -int 3   # 1 control + 2 option + 4 command + 8 shift
defaults write local.wisprring granolaKeyCode -int 5   # Granola key's macOS key code (5 = G)
defaults write local.wisprring granolaModifiers -int 3 # same numbering as above
defaults write local.wisprring voiceStartPhrase "dictate"   # voice words phrases
defaults write local.wisprring voiceSendPhrase "over and out"
defaults write local.wisprring voiceCancelPhrase "abort abort"
defaults write local.wisprring voiceNextPhrase "next chat"
defaults write local.wisprring voiceScrollPixels -int 400   # how far "scroll up/down" goes
defaults write local.wisprring voicePauseMs -int 400   # quiet time after send/cancel before acting
launchctl kickstart -k gui/$(id -u)/local.wisprring    # restart to apply
```

Wispr allows at most three keys in a shortcut. If you change the key, record the new
shortcut in Wispr by typing it on the keyboard.

To see the ring's raw reports (useful for a different ring), stop the login agent
and run the app once with `open --env WISPRRING_RAW=1 ~/Applications/WisprRing.app`.

## Rebuild after editing main.swift

```bash
./build.sh && launchctl kickstart -k gui/$(id -u)/local.wisprring
```

## Uninstall

```bash
launchctl bootout gui/$(id -u)/local.wisprring
rm ~/Library/LaunchAgents/local.wisprring.plist
rm -rf ~/Applications/WisprRing.app
defaults delete local.wisprring
```

Then remove WisprRing from Privacy & Security → Input Monitoring and Accessibility,
and change Wispr's hands-free shortcut back. To use the ring with your phone again,
unpair it from the Mac and pair it with the phone.

## Why only on a Mac

Everything happens in the helper app; the ring itself is unchanged. iPhone doesn't
let apps intercept a Bluetooth device like this, so on a phone the ring keeps its
original TikTok and camera-shutter behavior.

## License

[MIT](LICENSE)
