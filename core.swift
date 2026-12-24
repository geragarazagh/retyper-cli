// core.swift: the word follows the layout.
// A session event tap keeps the keys of the last few words in memory (never sent anywhere; on disk only the
// words of Exceptions.txt: one undone with ⌘Z, or retyped by hand twice). At the end of
// a word (Space, Return, Tab) the detector says whether it was typed in the wrong layout; if so the word is retyped and
// the layout switched. When the person switches the layout themself right after a word (any way: ⌥Space, Globe, Caps
// Lock, the menu), the word is retyped in the new layout unless it reads right as it is. Switching back, or ⌘Z, undoes.
//
// Why it is built this way:
// - The tap filters (not listen-only): at a word end it holds the boundary key back, posts Backspaces, the new text and
//   then the boundary key itself, all from inside the callback through CGEventTapPostEvent. Keys typed meanwhile wait
//   behind the callback, so a fix while the next word is already being typed can neither eat nor reorder them.
// - The detector takes about 50 µs a word (p99 150 µs), so it runs in the callback; the tap and every TIS call stay on
//   the main thread (Text Input Sources asserts off it on macOS 14+).
// - Only what the keys mean is kept: key code, Shift, Caps Lock and the layout they were typed in. The text on screen is
//   read back from the layout (UCKeyTranslate), so what is typed is not kept as text.
// - Our own events carry a marker in eventSourceUserData and the tap passes them by.
// - Secure Input (a password field): macOS gives the tap no keys at all, and the app types nothing while it is on.
//   Terminals other than Terminal.app don't turn it on at a password prompt, so a terminal line waiting for a password
//   is treated the same way, and a terminal line that no shell is editing gets no fix at Return or Tab (tty.swift).

import AppKit
import Carbon.HIToolbox
import ApplicationServices

let ownMarker: Int64 = 0x4C61_796F_7574   // "Layout"
let fenceMarker: Int64 = 0x4C61_796F_7575   // our own key that no app sees (Core.fence)

#if TRACE
func trace(_ s: @autoclosure () -> String) { FileHandle.standardError.write("\(String(format: "%.3f", CACurrentMediaTime())) \(s())\n".data(using: .utf8)!) }
#else
@inline(__always) func trace(_ s: @autoclosure () -> String) {}
#endif

/// On the main thread, from its run loop and not from a block of the main queue: an alert opened from such a block (Sparkle's
/// «You're up to date») holds that queue until it is closed. A click then forgot no word, and the next fix put its Backspaces
/// where the caret had gone; a terminal's password prompt went unseen (measured 2026-12-24; Unwindow's and HoldQ's way).
func onMain(after seconds: Double = 0, _ act: @escaping @MainActor () -> Void) {
    if seconds > 0 { DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + seconds) { onMain(act) }; return }
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { act() } }
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

/// One key as typed: its layout (index into the detector's layouts), or a word boundary.
struct Item {
    var key: Key
    var layout: Int
    var boundary: Character?   // " ", "\t", "\n"
}

/// The last fix or retype, while nothing else was typed after it: switching back or ⌘Z restores `orig`.
struct Action {
    var start: Int          // index in items where the changed span begins
    var count: Int          // items in the span (the words and the boundaries between them)
    var orig: [Item]        // the span as it was typed
    var origLayout: Int
    var auto: Bool
    var typed: String       // the last word as typed, for the exceptions
    var margin: Float = 0   // log10 odds the fix won by
    var steps: [Int] = []   // the Retype key's cycle over the span (cycle.swift), built at its first press
    var at = -1             // index in steps of the layout the span shows now; -1: as typed
    var caps = false        // a Caps Lock slip (caps.swift): `orig` still has the capitals, for ⌘Z
    var passed = false      // a clear fix the language key left standing: only ⌘Z still takes it back
}

/// After an automatic fix, switching back undoes it only when the fix was a close call. A clear one («ghbdtn» →
/// «привет», odds of 10^20) followed by the language key means the next word is in the other language: the switch
/// only switches. Measured on the test set (2026-11-11): 84 % of right fixes win by more than this, while the
/// collisions that go wrong in life («yt» → «не» 3.95) win by less. ⌘Z undoes any fix.
let undoBySwitchMargin: Float = 4.5

@MainActor final class Core {
    var detector: Detector?
    var models: [String: LangModel] = [:]
    let dataDir: URL
    var items: [Item] = []
    var cur: Int?                   // current layout, an index into detector.layouts
    var lastCyr: Int?
    var runStart = 0                // first item of the current run (since a switch, a fix or Return)
    var pending: Action?
    var again: Action?              // the Retype key took the span back as typed: pressed again, the cycle goes on
    var settled = false             // after an undo the next switch only switches
    var blind = false               // this word can't be followed key by key: nothing is done to it until its end
    var comboAt: CFTimeInterval?    // a key with ⌘ ⌃ or ⌥ came last: maybe the language key
    var comboCode = 0, comboCmd = false     // that key, and whether ⌘ was with it
    enum Clicked { case menu, text }
    var clicked: Clicked?           // a click came last, on a menu or elsewhere; nil: a key did
    var expectID: String?           // the layout we selected ourselves
    var rewriteUntil: CFTimeInterval = 0
    var capsOffUntil: CFTimeInterval = 0    // Caps Lock was switched off a moment ago (caps.swift)
    var exceptions = Exceptions()
    var lessons = Lessons()         // learned.swift
    private var taken: Set<String> = []     // taken back where nothing is written down (takenBack); until Retyper quits
    let source: CGEventSource? = {
        let s = CGEventSource(stateID: .privateState)
        s?.userData = ownMarker
        return s
    }()
    var enabled = true
    // manual.swift
    var manualKey = ManualKey.current
    var recording: ((ManualKey?) -> Void)?
    var tapMod = 0, tapDownAt: CFTimeInterval = 0, lastTap: (mod: Int, at: CFTimeInterval)?
    var selPending: SelectionChange?
    var borrowed: (items: [[(NSPasteboard.PasteboardType, Data)]], count: Int)?   // the clipboard while lines are pasted (manual.swift)
    var retypeQueued: CFTimeInterval?   // a press of the Retype key waits for its turn since then (manual.swift)
    var fences: [(at: CFTimeInterval, act: (CGEventTapProxy) -> Void)] = []
    var trimmed = 0                 // items dropped from the front so far (trim): a place kept over a fence moves by it
    var keysSeen = 0                // keys of the person's that passed the tap
    var resets = 0
    var retypeApp: pid_t?
    var treeAsked: Set<pid_t> = []  // apps whose Accessibility tree we asked for (manual.swift, askTree)
    var lineAt: (pid: pid_t, at: CFTimeInterval, line: Line)?   // tty.swift's answer for the app in front (line())
    var lineBusy = false
    let ttyQueue = DispatchQueue(label: "tty", qos: .userInitiated)
    var frontPid: pid_t = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0   // kept by main.swift
    var remote = isRemoteScreen(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)   // another computer's screen is in front: its keys are its own (remote.swift)
    var copiedByHand = false        // a real ⌘C or ⌘X while ours was under way
    var copying = false     // a ⌘C of the selection is under way (manual.swift, copySelection)   // the front app when the Retype key was pressed: typing waits for no app switch

    init(dataDir: URL) { self.dataDir = dataDir }

    // MARK: layouts

    static func enabledLayoutIDs() -> [String] {
        let filter = [kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary
        let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        return list.compactMap { s in
            guard let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { return nil }
            return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
        }
    }

    /// The focused text field when it belongs to a panel of another process than the front app (Spotlight on 26: it eats
    /// the first Backspace after typing, so «н» and the Retype key gave «нy», 2026-11-11), with its text, if that text
    /// can be set through Accessibility. Asked with a short timeout: this runs in the key tap.
    static func panelField() -> (AXUIElement, String)? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.05)
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &f) == .success, let fv = f,
              CFGetTypeID(fv) == AXUIElementGetTypeID() else { return nil }
        let el = fv as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 0.05)
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid != NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        var v: CFTypeRef?, settable: DarwinBoolean = false
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v) == .success, let text = v as? String,
              AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue else { return nil }
        trace("panel field: pid \(pid) «\(text)»")
        return (el, text)
    }

    /// A field of the front app that has completed what was typed: the end is selected right after it. The first Backspace takes
    /// only that («y» → «youtube.com» and the language key gave «yн»). True only when the text before the selection is `old`.
    static func completed(after old: String) -> Bool {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.05)
        var f: CFTypeRef?, r: CFTypeRef?, v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &f) == .success, let fv = f,
              CFGetTypeID(fv) == AXUIElementGetTypeID() else { return false }
        let el = fv as! AXUIElement, n = old.utf16.count
        AXUIElementSetMessagingTimeout(el, 0.05)
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &r) == .success, let rv = r,
              CFGetTypeID(rv) == AXValueGetTypeID(), AXValueGetValue(rv as! AXValue, .cfRange, &range), range.length > 0, n > 0, range.location >= n else { return false }
        var before = CFRange(location: range.location - n, length: n)
        guard let b = AXValueCreate(.cfRange, &before),
              AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, b, &v) == .success, let text = v as? String else { return false }
        return text.lowercased() == old.lowercased()
    }

    private static let selectedKeyboardFilter: CFDictionary = [
        kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
        kTISPropertyInputSourceIsSelected as String: true
    ] as CFDictionary

    /// Queries the selected keyboard input source via TISCreateInputSourceList instead of
    /// TISCopyCurrentKeyboardInputSource(): HIToolbox's TSMCurrentKeyboardInputSourceRefCreate ->
    /// isCopyInputSourceHistory leaks a <TSMInputSource> on layout changes (macOS 13, 26, 27)
    /// and is ~25x slower on the key-tap hot path.
    static func currentID() -> String? {
        guard let list = TISCreateInputSourceList(selectedKeyboardFilter, false)?.takeRetainedValue() as? [TISInputSource],
              let s = list.first,
              let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
    }

    func index(of id: String?) -> Int? { detector?.layouts.firstIndex { $0.id == id } }

    /// Builds the detector over the enabled layouts. The language models load off the main thread once (~70 ms);
    /// the layout tables come from TIS, which wants the main thread.
    func load(_ done: @escaping () -> Void) {
        let dir = dataDir
        DispatchQueue.global(qos: .userInitiated).async {
            var m: [String: LangModel] = [:]
            for l in ["en", "ru", "uk"] { m[l] = LangModel(lang: l, dir: dir) }
            DispatchQueue.main.async { self.models = m; self.rebuild(); done() }
        }
    }

    func rebuild() {
        guard !models.isEmpty else { return }
        let last = lastCyr.flatMap { detector?.layouts[$0].id }
        Detector.layoutCache = [:]
        var o = Options(); o.autoCyrillicPair = true
        detector = Detector(layoutIDs: Core.enabledLayoutIDs(), dataDir: dataDir, options: o, shared: models)
        reset("layouts")
        cur = index(of: Core.currentID())
        // The Cyrillic layout in use, else the one used last before the change, else the first in the list.
        let cyr = detector?.layouts.indices.filter { detector?.layouts[$0].script == .cyrillic } ?? []
        lastCyr = cyr.first { $0 == cur } ?? cyr.first { detector?.layouts[$0].id == last } ?? cyr.first
        trace("layouts \(detector?.layouts.map { $0.id } ?? []) cur \(String(describing: cur))")
    }

    /// Another app came to the front (main.swift): nothing typed before belongs here, and this app may have a layout of
    /// its own, which macOS has already selected.
    func appChanged(_ pid: pid_t?) {
        reset("app changed")
        cur = index(of: Core.currentID())
        if let cur, detector?.layouts[cur].script == .cyrillic { lastCyr = cur }
        expectID = nil   // a layout of ours still announced late is not the person's next press of the language key
        dropTrees(except: pid)
        if let pid { frontPid = pid; remote = isRemoteScreen(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) }
    }

    /// The system says the input source changed (main.swift).
    func sourceChanged() {
        let id = Core.currentID()
        trace("notification: current \(id ?? "-")")
        guard let c = index(of: id) else { cur = nil; reset("not a keyboard layout"); return }
        if c != cur { switched(to: c, nil) } else { expectID = nil }
    }

    /// The key that is ⌘Z, ⌘C or ⌘V in the layout in use: on Dvorak not the ones of QWERTY. Asked with ⌘, since a layout
    /// may change with it («Dvorak – QWERTY ⌘», Russian). Kept per layout: the ⌘Z check runs in the tap.
    private static var commandKeys: (id: String?, keys: [String: Int]) = (nil, [:])
    static func commandKey(_ letter: String) -> Int {
        let usual = ["z": kVK_ANSI_Z, "c": kVK_ANSI_C, "v": kVK_ANSI_V][letter] ?? 0
        let id = currentID()
        if commandKeys.id != id || id == nil {
            commandKeys = (id, [:])
            guard let list = TISCreateInputSourceList(selectedKeyboardFilter, false)?.takeRetainedValue() as? [TISInputSource], let s = list.first,
                  let raw = TISGetInputSourceProperty(s, kTISPropertyUnicodeKeyLayoutData) else { return usual }
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
            for code in 0..<51 {
                var dead: UInt32 = 0, len = 0, chars = [UniChar](repeating: 0, count: 4)
                data.withUnsafeBytes { p in
                    _ = UCKeyTranslate(p.bindMemory(to: UCKeyboardLayout.self).baseAddress!, UInt16(code), UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8),
                                       UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &len, &chars)
                }
                let c = String(utf16CodeUnits: chars, count: len)
                if ["z", "c", "v"].contains(c), commandKeys.keys[c] == nil { commandKeys.keys[c] = code }
            }
        }
        return commandKeys.keys[letter] ?? usual
    }

    // MARK: state

    func reset(_ why: String) {
        resets += 1
        blind = false
        if !items.isEmpty || pending != nil { trace("reset: \(why)") }
        items = []; runStart = 0; pending = nil; again = nil; settled = false; comboAt = nil; clicked = nil; deferred = nil; selPending = nil
    }

    /// What the line of the app in front waits for (tty.swift), as last measured. The tap callback only reads it: the
    /// measurement (all processes, the ttys of the app's own) runs on a queue of its own, started by keys when the
    /// answer is older than 0.1 s for a terminal or 2 s for another app. Measured inside the callback, it made macOS
    /// let a whole sentence through unfixed now and then on the test machine (6 scenarios of 333, 2026-11-13; none of
    /// 185 without it): a password is typed key by key, so the answer is ready well before its Return.
    func line() -> Line {
        let pid = frontPid
        // An old «password» would swallow the first key typed after the prompt is over: measured here, now (about 2 ms).
        if let l = lineAt, l.pid == pid, l.line == .password, CACurrentMediaTime() - l.at > 0.1 { lineAt = (pid, CACurrentMediaTime(), TTY.state(of: pid)) }
        let c = lineAt?.pid == pid ? lineAt : nil
        if !lineBusy, pid != 0, c == nil || CACurrentMediaTime() - c!.at > (c!.line == .none ? 2 : 0.1) {
            lineBusy = true
            let asked = CACurrentMediaTime()
            ttyQueue.async {
                let l = TTY.state(of: pid)
                onMain {
                    self.lineBusy = false
                    if let n = self.lineAt, n.pid == pid, n.at > asked { return }   // measured afresh in the tap meanwhile: that is newer
                    self.lineAt = (pid, CACurrentMediaTime(), l)
                }
            }
        }
        return c?.line ?? .none
    }

    /// Secure Input, or a terminal asking for a password: no keys kept, nothing typed.
    func secure() -> Bool { IsSecureEventInputEnabled() || line() == .password }

    func screen<C: Collection>(_ its: C) -> String where C.Element == Item {
        guard let d = detector else { return "" }
        return its.map { $0.boundary.map(String.init) ?? d.layouts[$0.layout].read($0.key) }.joined()
    }

    /// Start of the word that ends at `end` (exclusive): the item after the last boundary before it.
    func wordStart(before end: Int) -> Int {
        var i = end
        while i > 0, items[i - 1].boundary == nil { i -= 1 }
        return i
    }

    func trim() {
        let cut = items.count - 80
        guard cut > 0 else { return }
        if wordStart(before: items.count) < cut { reset("a word too long"); blind = true; return }   // only its tail would be retyped
        items.removeFirst(cut); trimmed += cut; runStart = max(0, runStart - cut)
        if let p = pending { if p.start >= cut { pending!.start -= cut } else { pending = nil } }
        if let p = again { if p.start >= cut { again!.start -= cut } else { again = nil } }
    }

    // MARK: posting

    func post(_ e: CGEvent?, _ proxy: CGEventTapProxy?) {
        guard let e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: ownMarker)
        if let proxy { e.tapPostEvent(proxy) } else { e.post(tap: .cgSessionEventTap) }
    }

    func press(_ code: CGKeyCode, _ flags: CGEventFlags = [], text: String? = nil, via proxy: CGEventTapProxy?) {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            e?.flags = flags
            if let text { let u = Array(text.utf16); e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
            post(e, proxy)
        }
    }

    /// Types text the way keys would: each character with the key that gives it in `layout` when there is one (some
    /// apps read the key code), and always with the character itself attached (what Cocoa, browsers and Electron read).
    func type(_ text: String, in layout: Int?, _ proxy: CGEventTapProxy?) {
        for c in text {
            if c == "\n" { press(36, via: proxy); continue }
            if c == "\t" { press(48, via: proxy); continue }
            let k = layout.flatMap { detector?.layouts[$0].key(for: c) }
            press(CGKeyCode(k?.code ?? 0), k?.shift == true ? .maskShift : [], text: String(c), via: proxy)
        }
    }

    /// Replaces what is on screen from item `start` to the end with `new`: Backspaces for what differs, then the rest
    /// typed. A common beginning is kept (numbers riding along in a back fix stay where they are).
    func replace(from start: Int, with new: [Item], typeIn layout: Int?, _ proxy: CGEventTapProxy?) {
        let old = Array(screen(items[start...])), now = Array(screen(new))
        var same = 0
        while same < old.count, same < now.count, old[same] == now[same] { same += 1 }
        // A panel's field (Spotlight) is set through Accessibility: keys there lose their first Backspace.
        if let (el, text) = Core.panelField(), text.hasSuffix(String(old)) {
            let set = String(text.dropLast(old.count)) + String(now)
            // A field may answer «success» and keep its text (setSelection knows such): then it is typed after all.
            var v: CFTypeRef?
            if AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, set as CFTypeRef) == .success,
               AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v) != .success || set == text || v as? String != text {
                items.replaceSubrange(start..., with: new)
                trace("retype «\(String(old))» -> «\(String(now))» (set in the panel's field)")
                return
            }
        }
        if same < old.count, Core.completed(after: String(old)) { press(51, via: proxy) }
        for _ in same..<old.count { press(51, via: proxy) }
        type(String(now[same...]), in: layout, proxy)
        items.replaceSubrange(start..., with: new)
        trace("retype «\(String(old))» -> «\(String(now))»")
    }

    func select(_ layout: Int) {
        guard let d = detector else { return }
        let id = d.layouts[layout].id
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let src = (TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource])?.first else { return }
        if Core.currentID() != id { expectID = id; TISSelectInputSource(src) }
        cur = layout
        if d.layouts[layout].script == .cyrillic { lastCyr = layout }
        // Keys already pressed may still carry the old layout's characters: for a moment they are re-read (see keyDown).
        rewriteUntil = CACurrentMediaTime() + 1
    }

    /// Runs `act` in the tap once every key pressed up to now has passed it. While the main thread waits for a busy app's
    /// answer, keys pay up before the tap; Backspaces posted from outside it would land behind them, in the next word. So a
    /// key of our own goes to the end of that line, and the edit is made when it comes through (review 2026-12-22).
    func fence(_ act: @escaping (CGEventTapProxy) -> Void) {
        let now = CACurrentMediaTime()
        fences.removeAll { now - $0.at > 3 }   // Secure Input or a tap switched off kept them away
        let s = CGEventSource(stateID: .privateState); s?.userData = fenceMarker
        // F20: a code no key has (127) is thrown away on the way, measured on 27.2; the tap swallows this one.
        guard let e = CGEvent(keyboardEventSource: s, virtualKey: CGKeyCode(kVK_F20), keyDown: true) else { return }
        e.flags = []
        e.setIntegerValueField(.eventSourceUserData, value: fenceMarker)
        fences.append((now, act))
        e.post(tap: .cgSessionEventTap)
    }

    // MARK: the tap

    /// nil swallows the event. Runs in the tap callback on the main thread.
    func handle(_ type: CGEventType, _ event: CGEvent, _ proxy: CGEventTapProxy) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        let mark = event.getIntegerValueField(.eventSourceUserData)
        if mark == ownMarker { return pass }
        if mark == fenceMarker { if !fences.isEmpty { fences.removeFirst().act(proxy) }; return nil }
        guard enabled, !remote || recording != nil, detector != nil else { return pass }   // recording: the keys go to our own window
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            clearTaps()
            // The window list is a WindowServer round trip: asked in the tap it held every click on the system while
            // the server was busy (6 s on a test machine, stress matrix 2026-11-27). Asked right after the click passes;
            // a block of the run loop runs before the next tap event, so a key typed after the click still finds the reset.
            let p = event.location
            onMain { [weak self] in
                guard let self else { return }
                if Core.onMenu(p) { self.clicked = .menu } else { self.reset("click"); self.clicked = .text }
            }
            return pass
        case .keyDown:
            // The Globe key of recent keyboards also sends a key of its own (179) beside its change of flags: no typing.
            if event.getIntegerValueField(.keyboardEventKeycode) == 179 { return pass }
            if recordKey(event) { return nil }
            if manualKeyDown(event, proxy) { return nil }
            clearTaps(); again = nil   // any other key ends the Retype key's cycle
            return keyDown(event, proxy) ? nil : pass
        case .flagsChanged:
            flagsChanged(event, proxy)
            return pass
        case .scrollWheel:
            clearTaps()   // ⌥ held for zoom with the wheel is never a tap
            return pass
        default:
            return pass
        }
    }

    /// True when the event was swallowed (and replaced by posted ones).
    private func keyDown(_ event: CGEvent, _ proxy: CGEventTapProxy) -> Bool {
        // Our own window in front (the Exceptions field): a word typed there is meant as typed, «yt» added there came
        // out «не» (2026-12-15). The layout is read again at the next app switch (main.swift).
        // The window takes the keyboard without bringing the app to the front, hence the second test. Not so an alert (Sparkle's
        // «You're up to date»): it calls itself key after the person has gone on to another app, and nothing was fixed there.
        if frontPid == getpid() || NSApp.windows.contains(where: { $0.isKeyWindow && ($0.styleMask.contains(.nonactivatingPanel) || NSApp.isActive) }) { reset("own window"); return false }
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        keysSeen += 1
        let f = event.flags
        // Globe with a letter (Globe+E, Globe+F) is a shortcut as much as ⌘ with one; arrows and F keys carry its flag too.
        let globe = f.contains(.maskSecondaryFn) && code < 51
        let cmd = f.contains(.maskCommand), ctrl = f.contains(.maskControl) || globe, opt = f.contains(.maskAlternate)
        let now = CACurrentMediaTime()
        // The layout may have changed a moment ago and the notification not arrived yet.
        let id = Core.currentID()
        if let c = index(of: id), c != cur { switched(to: c, proxy) }
        else if index(of: id) == nil && cur != nil { cur = nil; reset("not a keyboard layout") }
        guard let cur else { return false }
        // A menu clicked and no layout changed by it (the input menu clears this in switched()): Paste, Undo or Select All
        // may have changed the text or the selection, and a fix's Backspaces would land there (review 2026-12-22).
        if clicked == .menu { reset("menu command") }
        clicked = nil
        if line() == .password { reset("password prompt"); return false }
        // The person let go of the language key's modifier and typed on before our wait noticed: retype first.
        // Unless another shortcut (⌥⌫, ⌥←) came in between: the word may be gone.
        if let w = deferred, !(cmd || ctrl || opt) {
            deferred = nil
            if comboAt != nil, comboCode != w.code { reset("shortcut") } else if now - w.at < 3 { follow(w.new, from: w.old, proxy) }
        }

        if cmd && code == Core.commandKey("z") && !ctrl && !opt && !f.contains(.maskShift) {
            // Only right after the fix: after another shortcut (⌘V, ⌘A, ⌥←) ⌘Z is the app's own, and our Backspaces
            // would land in the pasted or selected text (2026-12-15).
            let fresh = comboAt == nil
            comboAt = nil
            if fresh, undo(proxy) { return true }
            reset("⌘Z"); return false
        }
        if cmd, copying, code == kVK_ANSI_C || code == kVK_ANSI_X || Core.commandKey("c") == code { copiedByHand = true }
        if cmd || ctrl || opt {
            // Perhaps the language key (⌥Space, ⌃Space…): nothing is decided until the next key or a layout change.
            // Held down it repeats: still the same press.
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return false }
            if comboAt != nil { reset("shortcut") }
            comboAt = now; comboCode = code; comboCmd = cmd; return false
        }
        if comboAt != nil { comboAt = nil; reset("shortcut") }
        // A key already pressed when Caps Lock was switched off still says it is on: it is meant without.
        let late = now < capsOffUntil && f.contains(.maskAlphaShift)
        if late { event.flags.remove(.maskAlphaShift) }
        let key = Key(UInt16(code), f.contains(.maskShift), f.contains(.maskAlphaShift) && !late)

        switch code {
        case kVK_Delete:
            // The caret is not back behind the last word: Tab moved to another field, or an editor indented the new line.
            if let b = items.last?.boundary, b != " " { reset("a line's end deleted"); return false }
            if !items.isEmpty { items.removeLast() }
            if items.count < runStart { runStart = items.count }
            pending = nil; settled = false
            return false
        case kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab:
            settled = false
            return boundary(code, event, proxy)
        case 0..<51:
            learn(); pending = nil; settled = false
            // Held down, a letter shows once in most apps (press-and-hold offers its accents) while the repeats keep coming;
            // a dead key shows with the next one. Backspaces counted by keys would eat the text before the word.
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 || detector?.layouts[cur].isDead(key) == true {
                reset("held or dead key"); blind = true
            }
            if !blind { items.append(Item(key: key, layout: cur, boundary: nil)); trim() }
            // Pressed before our layout switch reached the system: give it the character of the layout now selected.
            if now < rewriteUntil, let d = detector {
                let want = d.layouts[cur].read(key)
                var len = 0; var buf = [UniChar](repeating: 0, count: 8)
                event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &len, unicodeString: &buf)
                let got = String(utf16CodeUnits: buf, count: len)
                if !want.isEmpty, got != want {
                    let u = Array(want.utf16); event.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
                    trace("in flight «\(got)» -> «\(want)»")
                }
            }
            return false
        default:
            reset("key \(code)"); return false
        }
    }

    /// Space, Return or Tab: the auto fix happens here, before the key reaches the app (Return may send a message).
    private func boundary(_ code: Int, _ event: CGEvent, _ proxy: CGEventTapProxy) -> Bool {
        let ch: Character = code == kVK_Space ? " " : (code == kVK_Tab ? "\t" : "\n")
        learn(); pending = nil
        if blind { reset("the end of a word not followed"); return false }
        // Return and Tab end a run: a back fix never reaches over them, since retyping one would press it again
        // (send the line, move to the next field).
        defer { if ch != " " { runStart = items.count } }
        guard let d = detector, let cur else { return false }
        // A password typed in a terminal (tty.swift): forgotten, passed on as typed. A word ending in Return or Tab in
        // a terminal is changed only while a shell edits its own command line; with anything else in front (sudo, ssh,
        // tmux, where a remote password prompt can't be seen) it stays as typed and the line is forgotten.
        // At Return and Tab in a terminal the answer is taken fresh, here in the callback (about 0.4-2 ms, only in an
        // app with a terminal): a password typed ahead of its prompt is over before a cached answer catches up.
        var l = line()
        if l != .none && ch != " " { l = TTY.state(of: frontPid); lineAt = (frontPid, CACurrentMediaTime(), l) }
        switch l {
        case .password: reset("password prompt"); return false
        case .busy where ch != " ": reset("terminal busy at the line end"); return false
        default: break
        }
        let ws = wordStart(before: items.count)
        let word = items[ws...]
        func plain() -> Bool { items.append(Item(key: Key(UInt16(code), false), layout: cur, boundary: ch)); trim(); return false }
        guard !word.isEmpty, word.allSatisfy({ $0.layout == cur }) else { return plain() }
        let keys = word.map { $0.key }
        let typed = d.layouts[cur].read(keys)
        let bare = d.bare(keys), word1 = d.layouts[cur].read(bare)   // without its marks: what exceptions and lessons are about
        if exceptions.contains(typed) || left(word1) || left(d.trimmed(keys, in: cur)) { trace("exception «\(typed)»"); return plain() }
        // Words before it in this run, oldest first, and the word on screen just before it.
        var prevRun: [[Key]] = []; var prevScreen: String?
        var e = ws
        while e > 0, items[e - 1].boundary != nil { e -= 1 }
        if e > 0 { prevScreen = screen(items[wordStart(before: e)..<e]) }
        var starts: [Int] = []
        var i = e
        while i > runStart {
            let s = max(runStart, wordStart(before: i))
            // A word to be left alone is left alone by a back fix too, and nothing before it is reached over it.
            if left(d.trimmed(items[s..<i].map { $0.key }, in: cur)) { break }
            if items[s..<i].allSatisfy({ $0.layout == cur && $0.boundary == nil }) { prevRun.insert(items[s..<i].map { $0.key }, at: 0); starts.insert(s, at: 0) } else { break }
            i = s
            while i > runStart, items[i - 1].boundary != nil { i -= 1 }
        }
        let ctx = Detector.Context(prevScreen: prevScreen, prevRun: prevRun, lastCyrillic: lastCyr)
        if let slip = d.capsSlip(keys, typed: cur, ctx) {
            retypeCaps(slip.keys, from: ws, in: slip.target, typed: typed, ch, event, proxy)
            return true
        }
        var v = d.decide(keys, typed: cur, ctx)
        // Latin ↔ Cyrillic first; Russian ↔ Ukrainian only when that finds nothing (as measured, «Detector» in the card).
        if !isWrong(v) { v = d.decide(keys, typed: cur, ctx, cyrillicPair: true) }
        // A word the person has retyped by hand before (learned.swift), when the detector has nothing to say.
        var taught = false
        if !isWrong(v), let w = exceptions.written(word1), Learned.fits(after: prevScreen, typedIn: d.layouts[cur].script),
           let t = d.layouts.indices.first(where: { $0 != cur && Learned.norm(d.layouts[$0].read(bare)) == w }) { v = .wrong(target: t, back: 0); taught = true }
        trace("word «\(typed)» prev «\(prevScreen ?? "-")» run \(prevRun.count) -> \(v)")
        guard case let .wrong(target, back) = v else { return plain() }
        let start = back > 0 && back <= starts.count ? starts[starts.count - back] : ws
        let orig = Array(items[start...])
        let fixed = orig.map { var x = $0; if x.boundary == nil { x.layout = target }; return x }
        select(target)
        replace(from: start, with: fixed, typeIn: target, proxy)
        post(event.copy(), proxy)   // the boundary key itself, after the fix: Return may send a message, Tab may leave the field
        items.append(Item(key: Key(UInt16(code), false), layout: target, boundary: ch))
        // Undo by switching back or ⌘Z is only offered after a Space: after Return or Tab the caret may be elsewhere.
        if ch == " " {
            let rs = d.readings(keys, asTyped: cur)
            // By the better reading of the same letters, as the detector judged it: «что» in the Ukrainian layout is Russian.
            func letters(_ i: Int) -> String { rs[i].text.filter { $0.isLetter } }
            let score = rs.indices.filter { letters($0) == letters(target) }.map { rs[$0].score }.max() ?? rs[target].score
            pending = Action(start: start, count: orig.count, orig: orig, origLayout: cur, auto: true, typed: word1,
                             margin: taught ? 0 : score - rs[cur].score)   // 0: the language key takes it back too
        }
        runStart = items.count
        trim()
        return true
    }

    /// Caps Lock was on by accident (caps.swift): the word as it was meant, Caps Lock off, then the boundary key.
    private func retypeCaps(_ keys: [Key], from ws: Int, in target: Int, typed: String, _ ch: Character, _ event: CGEvent, _ proxy: CGEventTapProxy) {
        let orig = Array(items[ws...]), from = orig[0].layout
        trace("Caps Lock slip «\(typed)»")
        select(target)
        replace(from: ws, with: keys.map { Item(key: $0, layout: target, boundary: nil) }, typeIn: target, proxy)
        capsOffUntil = CACurrentMediaTime() + 1; rewriteUntil = capsOffUntil
        post(event.copy(), proxy)
        items.append(Item(key: Key(UInt16(event.getIntegerValueField(.keyboardEventKeycode)), false), layout: target, boundary: ch))
        if ch == " " { pending = Action(start: ws, count: orig.count, orig: orig, origLayout: from, auto: true, typed: typed, caps: true) }
        runStart = items.count
        trim()
        onMain { capsLockOff() }   // not in the tap: it asks the system
    }

    /// The person goes on from a Caps Lock slip with the language key or the Retype key: the capitals are no part of
    /// that any more, only ⌘Z brings them back.
    func dropCaps() {
        guard pending?.caps == true else { return }
        pending!.orig = pending!.orig.map { var x = $0; x.key.caps = false; return x }
        pending!.typed = pending!.typed.lowercased()
        pending!.caps = false
        // Typed in the right layout, only the capitals were wrong: nothing for a way back to teach.
        if items.indices.contains(pending!.start), items[pending!.start].layout == pending!.origLayout { pending!.auto = false }
    }

    /// The person goes on typing after a word retyped by hand: so it stays, and at the second time it is learned.
    private func learn() {
        guard let p = pending, !p.auto, !p.orig.contains(where: { $0.boundary != nil }), items.indices.contains(p.start) else { return }
        // Behind ssh, tmux or a script a password prompt cannot be seen (tty.swift), and what is learned stands as plain
        // text in Exceptions.txt: nothing is learned there.
        switch line() { case .busy, .password: return; default: break }
        let to = items[p.start].layout
        guard to != p.origLayout, let l = Learned(typed: p.typed, written: detector.map { $0.layouts[to].read($0.bare(p.orig.map { $0.key })) } ?? ""), let d = detector else { return }
        // What the detector fixes by itself needs no lesson: a person who presses the language key before every Space
        // would fill the list with ordinary words.
        let keys = p.orig.map { $0.key }, alone = Detector.Context(lastCyrillic: lastCyr)
        if isWrong(d.decide(keys, typed: p.origLayout, alone)) || isWrong(d.decide(keys, typed: p.origLayout, alone, cyrillicPair: true)) { return }
        if exceptions.written(l.typed) != l.written, lessons.add(l) { exceptions.learn(l); trace("learned «\(l.line)»") }
    }

    private func isWrong(_ v: Verdict) -> Bool { if case .wrong = v { return true }; return false }

    /// ⌘Z right after an automatic fix: the word goes back as typed, with its layout, and is remembered.
    private func undo(_ proxy: CGEventTapProxy) -> Bool {
        guard let p = pending, p.auto, p.start + p.count <= items.count else { return false }
        let tail = Array(items[(p.start + p.count)...])
        let back = tail.map { var x = $0; x.layout = p.origLayout; return x }
        select(p.origLayout)
        replace(from: p.start, with: p.orig + back, typeIn: p.origLayout, proxy)
        if !p.caps { takenBack(p.typed) }   // the word itself was right: «привет» is no exception
        pending = nil; settled = true; runStart = items.count
        trace("⌘Z undo, remembered «\(p.typed)»")
        return true
    }

    /// A fix was taken back: the word stays as typed from now on. Behind ssh, tmux or a script it may be a piece of a password
    /// (one with a Space in it, tty.swift), and Exceptions.txt is plain text: there it is kept in memory only, as learn() does.
    func takenBack(_ word: String) {
        lessons.forget(word)
        switch line() { case .busy, .password: taken.insert(Exceptions.norm(word)); default: exceptions.add(word) }
    }
    private func left(_ word: String) -> Bool { exceptions.has(word) || taken.contains(Exceptions.norm(word)) }

    // MARK: switching

    /// The layout changed: by us (ignored), or by the person, any way they like. Called from the notification or, when
    /// a key comes first, from the tap (then `proxy` is set).
    func switched(to new: Int, _ proxy: CGEventTapProxy?) {
        guard let d = detector else { return }
        let id = d.layouts[new].id
        let old = cur
        cur = new
        if d.layouts[new].script == .cyrillic { lastCyr = new }
        let click = clicked; clicked = nil
        if expectID == id { expectID = nil; return }
        expectID = nil
        again = nil
        if remote || secure() { reset("secure input"); return }
        // «Automatically switch to a document's input source»: a click into another window, or ⌘` and the like, changed the
        // layout, not the person. Nothing there was typed in the wrong one (review 2026-12-22).
        if click == .text { reset("the document's own layout"); return }
        // ⌘Space too, unless it is the language key: Spotlight may have a layout of its own.
        if comboAt != nil, comboCmd || comboCode == kVK_Tab, !Core.isLanguageKey(comboCode, comboCmd) {
            reset("the window's own layout"); return
        }
        if let c = comboAt, CACurrentMediaTime() - c > 0.6 { reset("shortcut") }
        let by = comboAt == nil ? -1 : comboCode
        comboAt = nil
        trace("switch \(old.map { d.layouts[$0].id } ?? "-") -> \(id)")
        // While ⌥ (or ⌘, ⌃) of the language key is still held, macOS's switching is not over: keys posted then made it
        // switch back (seen on 26, 8 ms later). So the retype waits for the modifiers to be let go, or for the next key.
        if proxy == nil {
            deferred = (new, old, CACurrentMediaTime(), by)
            if Core.modifiersHeld() { waitForRelease() } else { followFenced() }
            return
        }
        follow(new, from: old, proxy)
    }

    /// The retype itself is made in the tap, behind the keys already waiting there (fence): posted from here, its
    /// Backspaces would land after them. A key that comes first makes it itself (keyDown, `deferred`).
    private func followFenced() {
        // Nothing typed to change: no key of ours through everybody's taps at each switch.
        if items.isEmpty, let w = deferred { deferred = nil; follow(w.new, from: w.old, nil, alone: true); return }
        fence { proxy in
            guard let w = self.deferred else { return }
            self.deferred = nil
            if self.comboAt != nil, self.comboCode != w.code { self.reset("shortcut"); return }
            self.follow(w.new, from: w.old, proxy, alone: true)
        }
    }

    var deferred: (new: Int, old: Int?, at: CFTimeInterval, code: Int)?   // code: the key that switched

    /// The key of macOS's own «Select the previous / next input source», when it was changed there.
    static func isLanguageKey(_ code: Int, _ cmd: Bool) -> Bool {
        let all = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys") ?? [:]
        return ["60", "61"].contains { id in
            guard let p = ((all[id] as? [String: Any])?["value"] as? [String: Any])?["parameters"] as? [Int], p.count == 3 else { return false }
            return p[1] == code && (p[2] & (1 << 20) != 0) == cmd   // NSEvent's flags: ⌘
        }
    }

    static func modifiersHeld() -> Bool {
        !CGEventSource.flagsState(.combinedSessionState).intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty
    }

    private func waitForRelease() {
        onMain(after: 0.015) { [weak self] in
            guard let self, let w = self.deferred else { return }
            if Core.modifiersHeld() && CACurrentMediaTime() - w.at < 3 { self.waitForRelease(); return }
            self.followFenced()
        }
    }

    /// What a switch by the person does to the text: the span of our last change follows the layout (back where it was
    /// typed = undo), or the last word is retyped, or a selection converted.
    /// `alone`: no key of the person's is on its way.
    func follow(_ new: Int, from old: Int?, _ proxy: CGEventTapProxy?, alone: Bool = false) {
        guard let d = detector, cur == new else { return }
        dropCaps()
        defer { runStart = items.count }
        if settled { settled = false; trace("settled: only switch"); return }

        // After our fix or retype: the span follows the layout; back to where it was typed = undo.
        if let p = pending, p.start + p.count <= items.count {
            let tail = Array(items[(p.start + p.count)...])
            if new == p.origLayout && p.auto && p.margin > undoBySwitchMargin {
                trace("clear fix (\(p.margin)): only switch")
                if p.passed { pending = nil } else { pending!.passed = true }   // ⌘Z right after still takes it back
                return
            }
            if new == p.origLayout {
                replace(from: p.start, with: p.orig + tail, typeIn: new, proxy)
                if p.auto { takenBack(p.typed); trace("undo, remembered «\(p.typed)»") }
                pending = nil; settled = true
            } else {
                let span = p.orig.map { var x = $0; if x.boundary == nil { x.layout = new }; return x }
                replace(from: p.start, with: span + tail, typeIn: new, proxy)
            }
            return
        }

        // The last word: the caret touches it, or the word and one space after it.
        var end = items.count
        var touching = true
        if end > 0, items[end - 1].boundary == " " { end -= 1; touching = false }
        if end > 0, items[end - 1].boundary == nil {
            let ws = wordStart(before: end)
            let word = Array(items[ws..<end])
            let from = word[0].layout
            guard word.allSatisfy({ $0.layout == from }), from != new else { return }
            let keys = word.map { $0.key }
            // A key that gives the same character in both layouts ends the word for good («PDF-», a digit).
            let last = keys.last!
            if d.layouts[from].read(last) == d.layouts[new].read(last) { trace("same last key: only switch"); return }
            guard d.manualRetype(keys, typed: from, to: new, touching: touching) else { trace("gate: «\(d.layouts[from].read(keys))» stays"); return }
            let tail = Array(items[end...])
            let span = word.map { var x = $0; x.layout = new; return x }
            replace(from: ws, with: span + tail, typeIn: new, proxy)
            pending = Action(start: ws, count: word.count, orig: word, origLayout: from, auto: false, typed: d.layouts[from].read(d.bare(keys)))
            return
        }
        // Not in the tap: another app's Accessibility answer can take a while.
        if items.isEmpty, alone { let n = resets, k = keysSeen; onMain { if self.resets == n, self.keysSeen == k { self.convertSelection(to: new) } } }
    }

    // MARK: selection

    /// A selection in an editable text when the layout is switched: if the selected text reads much better in another
    /// layout (it was typed in the wrong one), it is retyped as the keys that made it read there, and that layout is
    /// selected; the same judgement as the automatic fix, over the whole selection. Text that reads right is left alone,
    /// so selecting a word and switching to type over it in the other language changes nothing.
    func convertSelection(to new: Int) {
        guard AXIsProcessTrusted(), case let .text(text, el) = Core.selection(), !text.isEmpty,
              let p = plan(text, preferred: new), var s = selectionCycle(text, preferred: new, first: p.target) else { return }
        retypeApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // The first step of the Retype key's cycle: that key pressed next goes on from here.
        s.element = el
        show(s, step: 0)
    }

    static func script(_ c: Character) -> Script { Detector.script(of: c) }

    /// A click on the menu bar or an open menu (the input menu among them) moves no caret.
    static func onMenu(_ p: CGPoint) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        for w in list {
            guard let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.contains(p) else { continue }
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            if (w[kCGWindowAlpha as String] as? Double ?? 1) == 0 { continue }
            // An overlay that lets clicks through (a cursor highlighter, a screen annotation tool) floats above the
            // menus or covers a whole screen; menus do neither. Look under it (security pass before 0.1, left then).
            if layer > Int(CGWindowLevelForKey(.popUpMenuWindow)) { continue }
            let menu = Int(CGWindowLevelForKey(.mainMenuWindow))
            if layer >= menu, NSScreen.screens.contains(where: { $0.frame.width <= r.width + 1 && $0.frame.height <= r.height + 1 }) { continue }
            return layer >= menu
        }
        return false
    }
}

// MARK: exceptions

/// Words an undo has taken back: never fixed automatically again. One plain file, a word per line, as typed
/// (lower case); the window's Exceptions row edits it.
struct Exceptions {
    static var file: URL {
        // executableURL, not argv[0]: run by name from PATH (the Homebrew symlink) argv[0] is the bare name, and the bundle
        // three levels above it is the current folder's, not the app's (measured 2026-11-23: version 0, settings unread).
        let real = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let bundle = Bundle(url: real.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) ?? .main
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Retyper")
        return dir.appendingPathComponent("Exceptions.txt")
    }
    private(set) var words: Set<String> = []
    private var learned: [String: String] = [:]   // «jr → ок» lines (learned.swift): typed to written
    private var stamp: Date?

    init() { reload() }

    static func norm(_ s: String) -> String { s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Of the file itself, not of a link to it, whose own date never moves.
    private static func changedAt() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path))?[.modificationDate] as? Date
    }

    mutating func reload() {
        stamp = Exceptions.changedAt()
        if Exceptions.unreadable { return }   // the words known so far go on holding
        let text = (try? String(contentsOf: Exceptions.file, encoding: .utf8)) ?? ""
        words = []; learned = [:]
        for line in text.split(whereSeparator: \.isNewline).map({ Exceptions.norm(String($0)) }) where !line.isEmpty {
            if let l = Learned(line: line) { learned[l.typed] = l.written } else { words.insert(line) }
        }
    }

    /// What a learned word is written as. Asked right after contains(), which has read the file again if it changed.
    func written(_ typed: String) -> String? { learned[Learned.norm(typed)] }

    /// Learned: it is no exception any more, and any other reading of it is forgotten.
    mutating func learn(_ l: Learned) {
        if Exceptions.unreadable { return }
        save(list.filter { Learned(line: $0)?.typed != l.typed && Exceptions.norm($0) != l.typed } + [l.line])
    }

    mutating func contains(_ typed: String) -> Bool {
        if Exceptions.changedAt() != stamp { reload() }   // edited in the window or by hand
        return words.contains(Exceptions.norm(typed))
    }

    /// The same without looking at the file again, right after contains().
    func has(_ typed: String) -> Bool { words.contains(Exceptions.norm(typed)) }

    mutating func add(_ typed: String) {
        // A file that exists but can't be read is left alone: saving would replace the list with this one word.
        if FileManager.default.fileExists(atPath: Exceptions.file.path), (try? String(contentsOf: Exceptions.file, encoding: .utf8)) == nil { return }
        // A learned word taken back is an exception from then on, not both.
        var w = list.filter { Learned(line: $0)?.typed != Exceptions.norm(typed) }; w.append(typed); save(w)
    }

    var list: [String] {
        ((try? String(contentsOf: Exceptions.file, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
    }

    /// The file exists but can't be read as UTF-8 text (another encoding, no permission): `list` reads it as empty.
    static var unreadable: Bool {
        FileManager.default.fileExists(atPath: file.path) && (try? String(contentsOf: file, encoding: .utf8)) == nil
    }

    /// What a person entered, as entries: «yt sysctl» is two words (one line with a space could never match), «jr → ок» one;
    /// none for a pair that can't be learned («d → в», one letter).
    static func entries(_ s: String) -> [String] {
        if s.contains("→") || s.contains("->") { return Learned(line: s).map { [$0.line] } ?? [] }
        return s.split(whereSeparator: \.isWhitespace).map { norm(String($0)) }
    }

    /// False when the file does not say what it was given: a full disk, a locked file, a folder of another user.
    @discardableResult mutating func save(_ list: [String]) -> Bool {
        // add's rule for every caller (the window, retyper-cli): a list built from an unreadable file lacks its words,
        // and saving it would replace them (or, empty, delete the file).
        if Exceptions.unreadable { return false }
        // One line a word: «jr» and «jr → ок» say the opposite of each other, and the later one is what is meant.
        var seen = Set<String>()
        let clean = Array(list.map(Exceptions.norm).reversed().filter { !$0.isEmpty && seen.insert(Learned(line: $0)?.typed ?? $0).inserted }.reversed())
        // Written through a link (the list kept in a synced folder), not over it.
        let fm = FileManager.default, file = Exceptions.file.resolvingSymlinksInPath()
        // The folder goes too when the list is empty, but only if nothing else is in it (rmdir refuses otherwise).
        if clean.isEmpty, file.path != Exceptions.file.path, fm.fileExists(atPath: file.path) { try? "".write(to: file, atomically: true, encoding: .utf8) }   // the link's file stays, empty
        else if clean.isEmpty { try? fm.removeItem(at: file); rmdir(Exceptions.file.deletingLastPathComponent().path) }
        else {
            try? fm.createDirectory(at: Exceptions.file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? (clean.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        }
        reload()
        return self.list.map(Exceptions.norm) == clean
    }
}
