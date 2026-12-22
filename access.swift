// access.swift: Accessibility allowed or taken away while the app runs.
// - Taken away: an active event tap whose permission is gone can hold up every click and key on the Mac, and macOS says
//   nothing to its owner. So the tap is dropped and asked for again at any change of the Accessibility list
//   (com.apple.accessibility.api, a notification every such app gets) and whenever macOS has switched the tap off:
//   making one fails without the permission, which is the one answer that is never stale.
// - Given: on macOS 27 a running process keeps the answer it got first, AXIsProcessTrusted stays false after the grant, and
//   only a process started later sees it (measured on 27.2, 2026-11-15). So a fresh copy of the app is asked
//   (--has-access), and once it says yes this one starts itself again.

import AppKit
import ApplicationServices

@MainActor final class Access {
    static let shared = Access()
    static let changed = Notification.Name("com.apple.accessibility.api")
    private var asking = false
    private var asked = false          // macOS's question was shown by this process: its own answer was no
    private var until = Date.distantPast
    private static let launched = ProcessInfo.processInfo.systemUptime
    var windowShown: () -> Bool = { false }

    /// macOS's own question, which leads to Privacy & Security; asked again whenever the window is opened without the grant.
    func ask() {
        guard !AXIsProcessTrusted() else { return }
        asked = true
        until = Date().addingTimeInterval(600)
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    /// Looks whether it was allowed meanwhile. `now`: something says it changed; else for ten minutes after the question,
    /// then only at such a sign. Not in the first minute unless asked here: should a fresh copy and a restarted one ever
    /// disagree, this would start itself again for good.
    func look(now: Bool = false) {
        guard !asking, !AXIsProcessTrusted(), now || Date() < until,
              asked || ProcessInfo.processInfo.systemUptime - Self.launched > 60, let exe = Bundle.main.executableURL else { return }
        asking = true
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = exe; p.arguments = ["--has-access"]; p.environment = [:]
            let yes = (try? p.run()) != nil && { p.waitUntilExit(); return p.terminationStatus == 0 }()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.asking = false
                    if yes && !AXIsProcessTrusted() { self.restart() }
                }
            }
        }
    }

    // `open` waits for this process to be gone: two copies would both hold the keys.
    private func restart() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while /bin/kill -0 $0 2>/dev/null; do /bin/sleep 0.1; done; exec /usr/bin/open -g \"$@\"", "\(getpid())", Bundle.main.bundlePath]
            + (windowShown() ? [] : ["--args", "--background"])
        p.environment = [:]
        guard (try? p.run()) != nil else { return }
        NSApp.terminate(nil)
    }
}
