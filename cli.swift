// The command line of Retyper's CLI edition, the only way to set it: there is no window. Run as retyper-cli (a symlink
// to Retyper.app/Contents/MacOS/Retyper) or as Retyper with a command:
//
//   retyper-cli fix [--from en|ru|uk] [--to en|ru|uk] [TEXT... | -]
//   retyper-cli exceptions list [--json] | add WORD... | remove WORD...   (the window's Exceptions, Edit…)
//   retyper-cli retype-key [KEY]       show or set the Retype key (the window's Retype pop-up)
//   retyper-cli login on|off           Open at Login (the window's switch)
//   retyper-cli start | stop           start it in the background / quit it (the window's Quit)
//   retyper-cli update                 check for an update now and install it silently (Check for Updates…)
//   retyper-cli status [--json]
//   retyper-cli --version | --help
//
// fix, exceptions, status, --version and --help answer the same as the windowed Retyper's retyper-cli
// (github.com/geragarazagh/retyper); status adds retypeKey and openAtLogin. The app itself is started with no command
// (double-click, `open`, the login agent) and just runs in the background.

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement

private let retyperCliName = "retyper-cli"

private let rtAppBundle: Bundle = {
    // executableURL, not argv[0]: run by name from PATH (the Homebrew symlink) argv[0] is the bare name, and the bundle
    // three levels above it is the current folder's, not the app's (measured 2026-11-23: version 0, settings unread).
    let real = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    let appURL = real.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return Bundle(url: appURL) ?? .main
}()

private var rtID: String { rtAppBundle.bundleIdentifier ?? "com.geragaraza.sourcekey" }
private var rtName: String { rtAppBundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Retyper" }

// Distributed notifications between retyper-cli and the running app (main.swift, updates.swift answer them).
let watchingKey = "watching"   // nosemgrep (the name of a settings key, not a secret): the process that hears the keys now; read by `status`
let rtSettingsChanged = Notification.Name("com.geragaraza.sourcekey.cli.settings")
let rtUpdateRequest = Notification.Name("com.geragaraza.sourcekey.cli.update")
let rtUpdateReply = Notification.Name("com.geragaraza.sourcekey.cli.update.reply")

// Open at Login is a launchd agent (Contents/Library/LaunchAgents/<id>.login.plist in the bundle) that runs this binary
// with --background and KeepAlive {Crashed = true}, Apple's standard way to keep a background app alive: launchd starts it
// again within seconds after a crash (SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP), and only then; a clean quit (`stop`,
// Sparkle's install), a Force Quit (SIGKILL) and a logout's SIGTERM leave it down (measured on HoldQ 2026-12-09).
// launchd watches only what it started itself, so while the job is registered
// the running copy must be the job's own:
// - a copy started any other way (`open`, a double-click, Sparkle's relaunch after an update) exits and has launchd start
//   the job once it is gone; `launchctl kickstart` without -k does nothing when the job already runs, so there is one copy
//   either way. Not while it still runs: a job copy started beside a LaunchServices copy never gets Apple events
//   (measured 2026-12-09: terminate() false, a quit event -600, so `stop` and `login off` could not quit it cleanly);
// - the job's copy quits any other copy still running (an unwatched one started before `login on`).
private var rtJobLabel: String { "\(rtID).login" }
var rtIsJob: Bool { ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == rtJobLabel }

// Asks launchd to start the login job (with restart: stop the running copy first and start it again); false when the
// job is not loaded (Open at Login off, waiting for approval, or launchd refused it), and the caller then runs or starts
// an unwatched copy, as with Open at Login off.
@discardableResult func rtKickstart(restart: Bool = false) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["kickstart"] + (restart ? ["-k"] : []) + ["gui/\(getuid())/\(rtJobLabel)"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

// The same, for a copy that is not the job's: a small shell waits for this process to end, then kickstarts the job, so
// the two copies never overlap (see above). False when the job is not loaded.
private func rtKickstartAfterExit() -> Bool {
    let target = "gui/\(getuid())/\(rtJobLabel)"
    let probe = Process()
    probe.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    probe.arguments = ["print", target]
    probe.standardOutput = FileHandle.nullDevice
    probe.standardError = FileHandle.nullDevice
    do { try probe.run() } catch { return false }
    probe.waitUntilExit()
    guard probe.terminationStatus == 0 else { return false }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; exec /bin/launchctl kickstart \"$2\"",
                   "sh", String(getpid()), target]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    return true
}

// Called when the binary runs as the app (no command): settles which copy runs, as above.
@MainActor func joinLoginJob() {
    if rtIsJob {
        let others = rtOthers()
        others.forEach { $0.terminate() }
        if !rtWait(5, { others.allSatisfy(\.isTerminated) }) { others.forEach { $0.forceTerminate() } }
    } else if rtLogin.status == .enabled, rtKickstartAfterExit() {
        exit(0)
    }
}

private func retyperAnswersForItself() -> Bool {
    typealias Lookup = @convention(c) (pid_t) -> pid_t
    let me = getpid()
    if let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") {
        let r = unsafeBitCast(f, to: Lookup.self)(me)
        if r > 0 { return r == me }
    }
    return getppid() == 1
}

private func rtFail(_ s: String) -> Never {
    FileHandle.standardError.write(Data((s + "\n").utf8))
    exit(1)
}

private func rtJSON(_ obj: Any) -> Never {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
          let text = String(data: data, encoding: .utf8) else { rtFail("Could not encode JSON.") }
    print(text)
    exit(0)
}

private func rtOthers() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: rtID).filter { $0.processIdentifier != getpid() }
}

private func rtRunning() -> Bool { !rtOthers().isEmpty }

// `open -g`: started by LaunchServices like a double-click, so it is a normal app process (with its own Accessibility
// grant), not a child of this one credited to the terminal.
private func rtOpen() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-g", rtAppBundle.bundlePath, "--args", "--background"]
    try? p.run()
    p.waitUntilExit()
}

// Runs the main run loop until `done` or the time is up; true when done.
@MainActor private func rtWait(_ seconds: Double, _ done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if done() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    return done()
}

private var rtLogin: SMAppService { SMAppService.agent(plistName: "\(rtID).login.plist") }

// MARK: the Retype key (the window's pop-up: Press ⌥/⇧/⌘/⌃ Twice, Customize… a shortcut, Off)

// The setting is read and written in the app's own domain by id, whatever Bundle.main is in this process; the keys and
// values are ManualKey.current's (manual.swift).
private func rtKeyRead() -> ManualKey {
    guard let k = CFPreferencesCopyAppValue("retypeKey" as CFString, rtID as CFString) as? Int else { return .standard }
    return ManualKey.valid(k, CFPreferencesCopyAppValue("retypeMods" as CFString, rtID as CFString) as? Int ?? 0) ?? .standard
}

private func rtKeyWrite(_ k: ManualKey) {
    let std = k == .standard
    CFPreferencesSetAppValue("retypeKey" as CFString, std ? nil : (k.key as CFNumber) as CFPropertyList, rtID as CFString)
    CFPreferencesSetAppValue("retypeMods" as CFString, std ? nil : (k.mods as CFNumber) as CFPropertyList, rtID as CFString)
    CFPreferencesAppSynchronize(rtID as CFString)
    DistributedNotificationCenter.default().postNotificationName(rtSettingsChanged, object: nil, userInfo: nil, deliverImmediately: true)
}

private let rtDoubles: [(String, Int)] = [("option-twice", optionKey), ("shift-twice", shiftKey), ("command-twice", cmdKey), ("control-twice", controlKey)]
private let rtModWords: [String: Int] = ["ctrl": controlKey, "control": controlKey, "⌃": controlKey, "opt": optionKey, "option": optionKey,
                                         "alt": optionKey, "⌥": optionKey, "shift": shiftKey, "⇧": shiftKey, "cmd": cmdKey, "command": cmdKey, "⌘": cmdKey]

/// option-twice … control-twice, off, or a shortcut as glyphs (⌃⌥R) the way status prints it.
private func rtKeySpec(_ k: ManualKey) -> String {
    if k.key == -2 { return "off" }
    if k.key == -1 { return rtDoubles.first { $0.1 == k.mods }?.0 ?? k.title }
    return k.title
}

/// The reverse: a double tap word, off, default, or a shortcut written ctrl+opt+r, ⌃⌥R or ⌃⌥Space. The window's rule for
/// a recorded shortcut holds: two modifiers, one of them ⌘, ⌥ or ⌃, or a function key (ManualKey.common).
@MainActor private func rtKeyParse(_ raw: String) -> ManualKey? {
    let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
    if s == "off" { return ManualKey(key: -2, mods: 0) }
    if s == "default" { return .standard }
    if let d = rtDoubles.first(where: { $0.0 == s }) { return ManualKey(key: -1, mods: d.1) }
    var mods = 0, rest = Substring(s)
    if s.contains("+") {
        var parts = s.split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.popLast(), !last.isEmpty else { return nil }
        for p in parts { guard let m = rtModWords[p.lowercased()] else { return nil }; mods |= m }
        rest = Substring(last)
    } else {
        while let c = rest.first, let m = rtModWords[String(c)] { mods |= m; rest = rest.dropFirst() }
    }
    let name = rest.uppercased()
    guard !name.isEmpty, let code = (0..<128).first(where: { ManualKey.keyName($0).uppercased() == name && Core.modOfKey($0) == 0 }) else { return nil }
    let fn = ManualKey.named[code]?.hasPrefix("F") ?? false
    guard mods & (cmdKey | optionKey | controlKey) != 0 || fn else { return nil }
    let k = ManualKey(key: code, mods: mods)
    return k.common ? nil : k
}

@MainActor private func rtRetypeKey(_ args: [String], usage: String) -> Never {
    guard args.count <= 1 else { rtFail(usage) }
    if let v = args.first {
        guard let k = rtKeyParse(v) else {
            rtFail("Not a Retype key: \(v). Use option-twice, shift-twice, command-twice, control-twice, off, default, a shortcut with two modifiers such as ctrl+opt+r (⇧⌘ with a letter that apps use is refused), or a function key.")
        }
        rtKeyWrite(k)
    }
    print("retypeKey: \(rtKeySpec(rtKeyRead()))")
    exit(0)
}

// MARK: update

// The running app owns its updater (one Sparkle per app, and the install replaces the bundle it runs from), so the
// check is asked of it; its replies are printed as they come. An installed update restarts Retyper by itself.
@MainActor private func rtUpdate() -> Never {
    guard rtRunning() else { rtFail("\(rtName) is not running; start it first: \(retyperCliName) start") }
    let before = rtAppBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    let center = DistributedNotificationCenter.default()
    var finished = false, heard = false, failed = false, installing: String?, last = Date()
    let request = ["id": UUID().uuidString]
    let token = center.addObserver(forName: rtUpdateReply, object: nil, queue: .main) { n in
        guard n.userInfo?["id"] as? String == request["id"] else { return }   // another command's replies
        let text = n.userInfo?["message"] as? String ?? ""
        let state = n.userInfo?["state"] as? String ?? ""
        MainActor.assumeIsolated {
            print(text)
            heard = true; last = Date()
            if state == "installing" { installing = n.userInfo?["version"] as? String }
            if state == "error" { failed = true }
            if state != "progress" { finished = true }
        }
    }
    // Sent again every second until the first reply: an app just started may not listen yet (HoldQ CLI, measured
    // 2026-12-09: a request right after `start` was lost). The id makes the repeats one request for the app, and
    // the app answers only a request that carries one.
    var sent = Date.distantPast
    // Three minutes from its last word, not from the start: a download may take longer.
    let answered = rtWait(3600) {
        if Date().timeIntervalSince(last) > 180 { return true }
        if !heard && Date().timeIntervalSince(sent) >= 1 {
            center.postNotificationName(rtUpdateRequest, object: nil, userInfo: request, deliverImmediately: true)
            sent = Date()
        }
        return finished
    }
    center.removeObserver(token)
    guard answered, finished else { rtFail("No answer from \(rtName) in 3 minutes.") }
    if failed { exit(1) }
    guard let installing else { exit(0) }
    let plist = rtAppBundle.bundleURL.appendingPathComponent("Contents/Info.plist")
    let updated = rtWait(120) {
        let v = (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String) ?? before
        return v != before && rtRunning()
    }
    guard updated else { rtFail("The update to \(installing) did not finish in 2 minutes.") }
    print("Updated to \(installing); running.")
    exit(0)
}

private func layoutKeys(_ word: String, in layout: Int, of d: Detector) -> [Key]? {
    let keys = d.keys(of: word[...], in: layout)
    return keys.contains(nil) ? nil : keys.compactMap { $0 }
}

@MainActor private func runFix(_ args: [String], usage: String) -> Never {
    var fromLang: String? = nil, toLang: String? = nil
    var textParts: [String] = []
    var i = 0, literal = false   // literal: after --, a lone «-» is text too
    while i < args.count {
        switch args[i] {
        case "--from":
            guard i + 1 < args.count else { rtFail(usage) }
            fromLang = args[i + 1]; i += 2
        case "--to":
            guard i + 1 < args.count else { rtFail(usage) }
            toLang = args[i + 1]; i += 2
        case "--":   // what follows is text, whatever it looks like
            textParts += args[(i + 1)...]; i = args.count; literal = true
        case let a where a.hasPrefix("--") && a.dropFirst(2).first?.isLetter == true:
            rtFail("Unknown flag \(a) (put -- before a text that begins with it).\n\(usage)")
        default:
            textParts.append(args[i]); i += 1
        }
    }
    for l in [fromLang, toLang].compactMap({ $0 }) where !["en", "ru", "uk"].contains(l) { rtFail("No such language: \(l). Use en, ru or uk.") }
    if toLang != nil && fromLang == nil { rtFail("--to needs --from: which layout was the text typed in?") }
    let input: String
    let piped = textParts.isEmpty || textParts == ["-"] && !literal
    if piped {
        guard let s = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) else { rtFail("The input is not UTF-8 text.") }
        input = s
    } else {
        input = textParts.joined(separator: " ")
    }

    guard let dataDir = rtAppBundle.resourceURL?.appendingPathComponent("data") else { rtFail("Language data missing from bundle.") }
    var models: [String: LangModel] = [:]
    for l in ["en", "ru", "uk"] { models[l] = LangModel(lang: l, dir: dataDir) }
    var opt = Options(); opt.autoCyrillicPair = true
    let detector = Detector(layoutIDs: Core.enabledLayoutIDs(), dataDir: dataDir, options: opt, shared: models)
    guard !detector.layouts.isEmpty else { rtFail("No keyboard layouts found.") }
    // The app corrects between the layouts switched on, and so does this: with only one language of the three nothing can change.
    let langs = Set(detector.layouts.compactMap(\.lang)).intersection(["en", "ru", "uk"])
    if langs.count < 2 {
        FileHandle.standardError.write(Data("Nothing to fix between: of en, ru and uk only \(langs.first ?? "none") is switched on in System Settings > Keyboard.\n".utf8))
    }

    for l in [fromLang, toLang].compactMap({ $0 }) where !detector.layouts.contains(where: { $0.lang == l }) {
        rtFail("No keyboard layout for \(l) is switched on in System Settings > Keyboard.")
    }

    // Direct conversion when --from and --to are both specified.
    if let fl = fromLang, let tl = toLang {
        guard let fIdx = detector.layouts.firstIndex(where: { $0.lang == fl }),
              let tIdx = detector.layouts.firstIndex(where: { $0.lang == tl }) else {
            rtFail("Layout not installed for --from \(fl) or --to \(tl).")
        }
        let out = detector.convert(input, fIdx, tIdx)
        print(out, terminator: piped ? "" : "\n")
        exit(0)
    }

    // Automatic word-by-word fix preserving whitespace, respecting Exceptions.txt.
    var exc = Exceptions()
    var ctx = Detector.Context()
    var tokens: [(isSpace: Bool, text: String)] = []
    var cur = "", inSpace = false
    for ch in input {
        let sp = ch.isWhitespace
        if cur.isEmpty { inSpace = sp; cur.append(ch) }
        else if sp == inSpace { cur.append(ch) }
        else { tokens.append((inSpace, cur)); inSpace = sp; cur = String(ch) }
    }
    if !cur.isEmpty { tokens.append((inSpace, cur)) }

    var wordIdxHistory: [Int] = []
    var lastLayout: Int? = nil
    for idx in tokens.indices {
        if tokens[idx].isSpace {
            if tokens[idx].text.contains(where: { $0.isNewline || $0 == "\t" }) { ctx.prevRun = []; wordIdxHistory = []; lastLayout = nil }
            continue
        }
        let word = tokens[idx].text
        if exc.contains(word) { ctx.prevScreen = word; ctx.prevRun = []; wordIdxHistory = []; continue }
        // Pick the layout that can type this word (preferring --from if given, else matching script).
        var typedIdx: Int? = nil
        var keys: [Key]? = nil
        if let fl = fromLang, let i = detector.layouts.firstIndex(where: { $0.lang == fl }), let ks = layoutKeys(word, in: i, of: detector) {
            typedIdx = i; keys = ks
        } else {
            let hasCyr = word.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
            let ordered = detector.layouts.indices.sorted { a, b in
                let ma = (detector.layouts[a].script == (hasCyr ? .cyrillic : .latin)) ? 0 : 1
                let mb = (detector.layouts[b].script == (hasCyr ? .cyrillic : .latin)) ? 0 : 1
                return ma < mb
            }
            for i in ordered {
                if let ks = layoutKeys(word, in: i, of: detector) { typedIdx = i; keys = ks; break }
            }
        }
        guard let t = typedIdx, let ks = keys else {
            ctx.prevScreen = word; ctx.prevRun = []; wordIdxHistory = []; lastLayout = nil
            continue
        }
        let bare = detector.bare(ks), plain = detector.layouts[t].read(bare)
        if exc.has(plain) || exc.has(detector.trimmed(ks, in: t)) { ctx.prevScreen = word; ctx.prevRun = []; wordIdxHistory = []; continue }   // «yt!» for «yt»
        if lastLayout != nil && lastLayout != t { ctx.prevRun = []; wordIdxHistory = [] }
        lastLayout = t

        // «пРИВЕТ»: Caps Lock left on, as the app sees it (caps.swift). In a text it shows as the case of each letter turned over.
        let turned = ks.map { k in Key(k.code, detector.layouts[t].read(k).contains(where: \.isLetter) ? !k.shift : k.shift, true) }
        // Not from Latin to Latin: whether Caps Lock was on a finished text does not say, and «iOS» or «eBAY» is meant. Nor
        // capitals with no vowel among them: «мРНК» is an abbreviation, though «мрнк» stands in the word list.
        if let slip = detector.capsSlip(turned, typed: t, ctx), detector.layouts[slip.target].script == .cyrillic || detector.layouts[t].script == .cyrillic,
           detector.layouts[slip.target].read(slip.keys).lowercased().contains(where: { "аеёиоуыэюяіїєaeiouy".contains($0) }) {
            tokens[idx].text = detector.layouts[slip.target].read(slip.keys)
            ctx.prevScreen = tokens[idx].text; ctx.prevRun = []; wordIdxHistory = []; lastLayout = slip.target
            if detector.layouts[slip.target].script == .cyrillic { ctx.lastCyrillic = slip.target }
            continue
        }

        var verdict = detector.decide(ks, typed: t, ctx, cyrillicPair: false)
        // The app's own order (core.swift, boundary): Latin ↔ Cyrillic, Russian ↔ Ukrainian, then the words learned.
        var wrong = false
        if case .wrong = verdict { wrong = true }
        if !wrong { verdict = detector.decide(ks, typed: t, ctx, cyrillicPair: true); if case .wrong = verdict { wrong = true } }
        if !wrong, let w = exc.written(plain), Learned.fits(after: ctx.prevScreen, typedIn: detector.layouts[t].script),
           let to = detector.layouts.indices.first(where: { $0 != t && Learned.norm(detector.layouts[$0].read(bare)) == w }) { verdict = .wrong(target: to, back: 0) }
        switch verdict {
        case .wrong(let target, let back):
            let fixed = detector.layouts[target].read(ks)
            tokens[idx].text = fixed
            if back > 0 {
                let n = min(back, min(ctx.prevRun.count, wordIdxHistory.count))
                for k in 0..<n {
                    let prevTokIdx = wordIdxHistory[wordIdxHistory.count - 1 - k]
                    let prevKeys = ctx.prevRun[ctx.prevRun.count - 1 - k]
                    tokens[prevTokIdx].text = detector.layouts[target].read(prevKeys)
                }
            }
            ctx.prevScreen = fixed
            if detector.layouts[target].script == .cyrillic { ctx.lastCyrillic = target }
            ctx.prevRun = []; wordIdxHistory = []; lastLayout = target
        case .unsure:
            ctx.prevScreen = word
            ctx.prevRun.append(ks); wordIdxHistory.append(idx)
        case .right:
            ctx.prevScreen = word
            if detector.layouts[t].script == .cyrillic { ctx.lastCyrillic = t }
            ctx.prevRun.append(ks); wordIdxHistory.append(idx)   // «d 5 vfhnf»: the number rides along, as in the app
        }
    }
    let result = tokens.map(\.text).joined()
    print(result, terminator: piped ? "" : "\n")
    exit(0)
}

@MainActor private func runExceptions(_ args: [String], usage: String) -> Never {
    guard let sub = args.first else { rtFail(usage) }
    let tail = Array(args.dropFirst())
    var exc = Exceptions()
    switch sub {
    case "list":
        let json = tail == ["--json"]
        guard tail.isEmpty || json else { rtFail(usage) }
        let list = exc.list
        if json { rtJSON(list) }
        for w in list { print(w) }
        exit(0)
    case "add":
        guard !tail.isEmpty else { rtFail(usage) }
        if Exceptions.unreadable { rtFail("\(Exceptions.file.path) can't be read as UTF-8 text; left as it is.") }
        var cur = exc.list
        var added: [String] = []
        for raw in tail where Exceptions.entries(raw).isEmpty && !Exceptions.norm(raw).isEmpty { rtFail("Not a pair to learn: \(raw). Two letters at least on both sides, like «jr → ок».") }
        for w in tail.flatMap(Exceptions.entries) {
            guard !w.isEmpty else { continue }
            if !cur.map(Exceptions.norm).contains(w) { cur.append(w); added.append(w) }
        }
        guard exc.save(cur) else { rtFail("\(Exceptions.file.path) could not be written; nothing was added.") }
        print(added.isEmpty ? "Already in exceptions." : "Added: \(added.joined(separator: ", "))")
        exit(0)
    case "remove":
        guard !tail.isEmpty else { rtFail(usage) }
        if Exceptions.unreadable { rtFail("\(Exceptions.file.path) can't be read as UTF-8 text; left as it is.") }
        let drop = Set(tail.map(Exceptions.norm) + tail.flatMap(Exceptions.entries))
        let before = exc.list
        // A learned word («jr → ок») goes by its line or by either of its two words.
        let after = before.filter { w in
            if drop.contains(Exceptions.norm(w)) { return false }
            guard let l = Learned(line: w) else { return true }
            return !drop.contains(l.typed) && !drop.contains(l.written) && !tail.contains { Learned(line: $0) == l }
        }
        guard exc.save(after) else { rtFail("\(Exceptions.file.path) could not be written; nothing was removed.") }
        let n = before.count - after.count
        print(n == 0 ? "None removed." : "Removed \(n) \(n == 1 ? "word" : "words").")
        exit(0)
    default:
        rtFail(usage)
    }
}

private func rtWatching() -> Bool {
    CFPreferencesAppSynchronize(rtID as CFString)
    guard let tap = CFPreferencesCopyAppValue(watchingKey as CFString, rtID as CFString) as? Int else { return false }
    return rtOthers().contains { Int($0.processIdentifier) == tap }
}

private let rtAccessHint = "Retyper does not hear the keys: turn it on in System Settings > Privacy & Security > Accessibility (macOS 27: «Device Control and Data Access»)."

@MainActor private func runStatus(_ args: [String], usage: String) -> Never {
    let json = args == ["--json"]
    guard args.isEmpty || json else { rtFail(usage) }
    let version = rtAppBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    let running = rtRunning()
    // The grant of the terminal running this command, not Retyper's: macOS credits a child of a terminal to the terminal
    // (its responsible process), and the running app has no control channel to ask. Said so in the name and the text, so an
    // agent never reads "yes" as "the app can type" (2026-11-24: the key was called accessibility).
    let access = AXIsProcessTrusted()
    // The running copy writes its process number once its tap is on (main.swift, tapOn): that, and only that, says it works.
    let watching = rtWatching()
    let secure = IsSecureEventInputEnabled()   // some app keeps every key to itself: a password field, or one that forgot to let go
    let layouts = Core.enabledLayoutIDs()
    let exc = Exceptions().list
    if json {
        rtJSON([
            "version": version,
            "running": running,
            "watching": watching,
            "secureInput": secure,
            "exceptionsReadable": !Exceptions.unreadable,
            "terminalAccessibility": access,
            "layouts": layouts,
            "exceptionsCount": exc.count,
            "exceptionsFile": Exceptions.file.path,
            "retypeKey": rtKeySpec(rtKeyRead()),
            "openAtLogin": rtLogin.status == .enabled,
        ])
    }
    print("version: \(version)")
    print("running: \(running ? "yes" : "no")")
    print("watching: \(watching ? "yes" : "no")\(running && !watching ? " (Retyper does not hear the keys: it needs its own Accessibility grant)" : watching && secure ? " (but no keys now: some app has Secure Input on, as in a password field)" : "")")
    print("terminalAccessibility: \(access ? "yes" : "no") (this terminal's grant, not Retyper's; Retyper's is in System Settings > Privacy & Security > Accessibility, on macOS 27 «Device Control and Data Access»)")
    print("layouts: \(layouts.joined(separator: ", "))")
    print("exceptions: \(Exceptions.unreadable ? "can't be read as UTF-8 text" : "\(exc.count)") (\(Exceptions.file.path))")
    print("retypeKey: \(rtKeySpec(rtKeyRead()))")
    print("openAtLogin: \(rtLogin.status == .enabled ? "yes" : "no")")
    exit(0)
}

@MainActor func runRetyperCLI(_ rawArgs: [String]) -> Bool {
    let exe = rtAppBundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String ?? "Retyper"
    let named = URL(fileURLWithPath: rawArgs[0]).lastPathComponent != exe
    let rest = Array(rawArgs.dropFirst())
    let usage = """
    Usage: \(retyperCliName) fix [--from en|ru|uk] [--to en|ru|uk] [TEXT... | -]
           \(retyperCliName) exceptions list [--json]
           \(retyperCliName) exceptions add WORD...
           \(retyperCliName) exceptions remove WORD...
           \(retyperCliName) retype-key [KEY]     shows or sets the Retype key: option-twice (default), shift-twice,
                                            command-twice, control-twice, off, or a shortcut such as ctrl+opt+r
           \(retyperCliName) login on|off         turns Open at Login on or off
           \(retyperCliName) start | stop         starts Retyper in the background / quits it
           \(retyperCliName) update               checks for an update now and installs it silently
           \(retyperCliName) status [--json]
           \(retyperCliName) --version | --help
    """
    let guiFlags: Set<String> = ["--login", "--background"]
    guard let cmd = rest.first else {
        if named || isatty(STDIN_FILENO) != 0 { print(usage); exit(0) }   // the binary of a downloaded image, run in a terminal: no app starts there
        return false
    }
    switch cmd {
    case "--help", "-h":
        print(usage); exit(0)
    case "--version", "-V":
        let v = rtAppBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let n = rtAppBundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Retyper"
        print("\(n) \(v)"); exit(0)
    case "fix", "exceptions", "status", "retype-key", "login", "start", "stop", "update":
        break
    default:
        if named || (cmd.hasPrefix("--") && !guiFlags.contains(cmd)) { rtFail(usage) }
        return false
    }
    if retyperAnswersForItself() {
        rtFail("\(retyperCliName) runs from a terminal or script, not launched as an app or launchd job.")
    }
    let tail = Array(rest.dropFirst())
    switch cmd {
    case "fix": runFix(tail, usage: usage)
    case "exceptions": runExceptions(tail, usage: usage)
    case "status": runStatus(tail, usage: usage)
    case "retype-key": rtRetypeKey(tail, usage: usage)
    case "update":
        guard tail.isEmpty else { rtFail(usage) }
        rtUpdate()
    case "login":
        guard tail.count == 1, let on = ["on": true, "off": false][tail[0]] else { rtFail(usage) }
        let wasRunning = rtRunning()
        do {
            if on {
                if rtLogin.status == .requiresApproval {
                    rtFail("Open at Login waits for approval: System Settings > General > Login Items & Extensions, turn \(rtName) on.")
                }
                // The job starts its own copy at once (RunAtLoad). A copy already running is quit first so the two never
                // overlap: after an overlap LaunchServices answered every later `open` with error -600 (measured on
                // HoldQ 2026-12-09). Already on: nothing is quit, the job's copy is the running one.
                if rtLogin.status != .enabled && rtRunning() {
                    rtOthers().forEach { $0.terminate() }
                    guard rtWait(10, { !rtRunning() }) else { rtFail("\(rtName) did not quit; Open at Login left off.") }
                }
                try rtLogin.register()
            } else if rtLogin.status == .enabled || rtLogin.status == .requiresApproval {
                // Removing the job makes launchd kill the copy it runs at once, by signal, with no quit path (measured on
                // HoldQ 2026-12-09). Open at Login off asks for no quit, so a running copy is quit cleanly first, as
                // `stop` does, and started again after, unwatched as any start with Open at Login off.
                if wasRunning {
                    rtOthers().forEach { $0.terminate() }
                    guard rtWait(10, { !rtRunning() }) else { rtFail("\(rtName) did not quit; Open at Login left on.") }
                }
                try rtLogin.unregister()
                if wasRunning { rtOpen() }
            }
        } catch {
            if wasRunning && !rtRunning() { rtOpen() }   // quit above for the change that did not come
            rtFail("Open at Login could not be turned \(on ? "on" : "off"): \(error.localizedDescription)")
        }
        let now = rtLogin.status == .enabled
        if on && rtLogin.status == .requiresApproval {
            if wasRunning && !rtRunning() { rtOpen() }
            rtFail("Open at Login waits for approval: System Settings > General > Login Items & Extensions, turn \(rtName) on.")
        }
        guard now == on else { rtFail("Open at Login is still \(now ? "on" : "off").") }
        print("openAtLogin: \(on ? "yes" : "no")"); exit(0)
    case "start":
        guard tail.isEmpty else { rtFail(usage) }
        if !rtRunning() && !(rtLogin.status == .enabled && rtKickstart()) { rtOpen() }
        guard rtWait(10, rtRunning) else { rtFail("\(rtName) did not start." + (rtLogin.status == .enabled ? " Its login job may be stuck: \(retyperCliName) login off, then login on." : "")) }
        print("running: yes")
        // Running is not yet working: with no permission it hears no key, and there is no window to say so.
        let hears = rtWait(5, rtWatching)
        print("watching: \(hears ? "yes" : "no")")
        print("openAtLogin: \(rtLogin.status == .enabled ? "yes" : "no")")
        if !hears { FileHandle.standardError.write(Data((rtAccessHint + "\n").utf8)) }
        exit(0)
    case "stop":
        guard tail.isEmpty else { rtFail(usage) }
        rtOthers().forEach { $0.terminate() }
        if !rtWait(5, { !rtRunning() }) { rtOthers().forEach { $0.forceTerminate() } }
        guard rtWait(5, { !rtRunning() }) else { rtFail("\(rtName) did not quit.") }
        print("running: no"); exit(0)
    default: rtFail(usage)
    }
}
