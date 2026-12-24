// Retyper, the CLI edition: the same function as the windowed Retyper (github.com/geragarazagh/retyper) with no window at
// all: every setting the window had is a command of retyper-cli (cli.swift), updates install themselves silently
// (updates.swift). Nothing in the Dock or the menu bar; the work is core.swift.
// The only permission is Accessibility (macOS 27: «Device Control and Data Access»), for the event tap and for posting
// the retyped keys. No network except Sparkle's daily look at the update feed; no logs; the one file kept is Exceptions.txt.

import AppKit
import ApplicationServices
import Carbon.HIToolbox

if CommandLine.arguments.dropFirst() == ["--has-access"] { exit(AXIsProcessTrusted() ? 0 : 1) }   // access.swift; before the commands, which refuse it
_ = MainActor.assumeIsolated { runRetyperCLI(CommandLine.arguments) }
MainActor.assumeIsolated { joinLoginJob() }

private var tapPort: CFMachPort?
private weak var tapCore: Core?

@MainActor func startTap(_ core: Core) -> Bool {
    tapCore = core
    let mask = [CGEventType.keyDown, .flagsChanged, .scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { proxy, type, event, _ in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Switched off for being slow, or because the permission is gone: made anew, which only works with it. Keys
            // pressed meanwhile are missing from the word, and a fix would delete the wrong letters.
            MainActor.assumeIsolated { tapCore?.reset("tap switched off"); onMain { (NSApp.delegate as? App)?.remakeTap() } }
            return Unmanaged.passUnretained(event)
        }
        // The callback runs on the main run loop, where the tap was added.
        // nil from handle swallows the key; `tapCore?.handle(...) ?? pass` would have passed it anyway.
        return MainActor.assumeIsolated {
            guard let core = tapCore else { return Unmanaged.passUnretained(event) }
            return core.handle(type, event, proxy)
        }
    }, userInfo: nil) else { return false }
    tapPort = port
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
    return true
}

@MainActor func stopTap() {
    guard let port = tapPort else { return }
    tapPort = nil
    CFMachPortInvalidate(port)   // takes its run loop source with it; a tapEnable(false) would be told to the callback
}

@MainActor final class App: NSObject, NSApplicationDelegate {
    var core: Core!
    var tapOn = false {
        didSet {   // for `retyper-cli status`
            if tapOn { UserDefaults.standard.set(Int(ProcessInfo.processInfo.processIdentifier), forKey: watchingKey) }   // nosemgrep (a process number for `status`, not a secret)
            else { UserDefaults.standard.removeObject(forKey: watchingKey) }
        }
    }

    // It has no window: in front, it would only take the keys away from the app being typed in.
    func applicationDidBecomeActive(_ n: Notification) { NSApp.hide(nil) }

    func applicationDidFinishLaunching(_ n: Notification) {
        let data = Bundle.main.resourceURL!.appendingPathComponent("data")
        core = Core(dataDir: data)
        Updates.shared.start()
        // `retyper-cli retype-key` writes the setting and tells the running app to read it again (the window set it here).
        // Delivered at once, as the input source notifications below are.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(settingsChanged), name: rtSettingsChanged,
                                                            object: nil, suspensionBehavior: .deliverImmediately)
        Access.shared.needed = { [weak self] in self?.tapOn == false }
        core.load { [weak self] in self?.tryTap() }

        // Delivered at once: by default a background app gets distributed notifications coalesced, late or never
        // (measured on 26: a ⌥Space switch brought none in 1.5 s, a switch from the menu one after 0.56 s).
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(self, selector: #selector(sourceChanged), name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                       object: nil, suspensionBehavior: .deliverImmediately)
        dn.addObserver(self, selector: #selector(sourcesChanged), name: NSNotification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String),
                       object: nil, suspensionBehavior: .deliverImmediately)
        // queue nil: posted on the main thread as it is, while .main is the queue an open alert holds (onMain).
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] n in
            let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated { self?.core.appChanged(pid) }
        }
        // A swipe to another full-screen window of the same app: no app comes to the front, the caret is elsewhere.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.core.reset("another Space") }
        }
        // Some app's Accessibility changed, perhaps this one's. The notification comes a moment before the change holds.
        dn.addObserver(self, selector: #selector(accessChanged), name: Access.changed, object: nil, suspensionBehavior: .deliverImmediately)
        if !AXIsProcessTrusted() { askAccess() }
    }

    @objc func sourceChanged() {
        core.sourceChanged()
    }

    @objc func sourcesChanged() { core.rebuild() }

    @objc func settingsChanged() { core.manualKey = ManualKey.current }

    // macOS's own question, which leads to Privacy & Security; asked at launch without the grant (no window to ask it again).
    func askAccess() {
        Access.shared.ask()
        if looks > 0 { tryTap() }
    }

    // Quit, or an update putting itself in, within two seconds of pasted lines: the clipboard is still the person's.
    func applicationWillTerminate(_ n: Notification) { core.giveBack() }

    // Accessibility can be granted at any moment: look every two seconds while the answer is awaited (access.swift), else
    // twice a minute; macOS's news of a change, and the question asked again, bring a look at once.
    private var looks = 0
    func tryTap() {
        guard !tapOn else { return }
        looks += 1
        let n = looks
        if AXIsProcessTrusted() && startTap(core) { tapOn = true; UserDefaults.standard.removeObject(forKey: Access.restarted); return }
        Access.shared.look()
        onMain(after: Access.shared.expecting ? 2 : 30) { [weak self] in if self?.looks == n { self?.tryTap() } }
    }

    @objc func accessChanged() {
        onMain(after: 0.5) { [weak self] in
            guard let self else { return }
            Access.shared.changedNow()
            if self.tapOn { self.remakeTap() } else if self.looks > 0 { self.tryTap() }   // 0: the language models still load
        }
    }

    func remakeTap() {
        guard tapOn else { return }
        stopTap()
        core.reset("tap made anew")
        tapOn = startTap(core)
        if !tapOn { tryTap() }
    }

    // Opened again (double-click, `open`) while running: there is no window to show, so nothing happens.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { false }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
