# AGENTS.md — Retyper (CLI edition)

Retyper with no window: local macOS keyboard-layout fixer (no text leaves the Mac; `ghbdtn` → `привет`, `en`/`ru`/`uk`) in plain Swift + AppKit + Carbon TIS; every setting is a `retyper-cli` command and Sparkle updates install silently. The windowed Retyper is a separate repo (geragarazagh/retyper); this one is a copy of its source with the window cut out (window.swift, keyrow.swift, exceptions.swift dropped). The function files (core, detect, manual, cycle, tty) are the same code: a fix there goes into both repos. No Xcode project; `./build` compiles directly with `swiftc`.

## Architecture

- `main.swift` — entry point, session `CGEventTap`, input-source observers, Accessibility prompt at launch; re-reads the Retype key when `retyper-cli retype-key` posts `com.geragaraza.sourcekey.cli.settings`.
- `cli.swift` — `retyper-cli` (`fix`, `exceptions list|add|remove`, `retype-key`, `login on|off`, `start`, `stop`, `update`, `status`, `--version`, `--help`) with the `retyperAnswersForItself()` guard; Open at Login as a launchd job running the app with `KeepAlive {Crashed}` (restarted after a crash, not after a clean quit) and `joinLoginJob()`, which keeps the running copy the job's own (any other launch kickstarts the job and exits; `login on`/`off` quit the running copy cleanly first, since unregistering kills the job's copy by signal). `fix`, `exceptions`, `status` fields are the windowed edition's; `status` adds `retypeKey`, `openAtLogin`.
- `updates.swift` — Sparkle 2.10.1 with a user driver that shows nothing: automatic download, installed at once through `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`; `retyper-cli update` asks the running app over a distributed notification (with an id; requests without one are ignored, replies carry it) and prints its replies.
- `access.swift` — Accessibility given or taken away while the app runs (the windowed repo's file, unchanged).
- `detect.swift` — 100k-word frequency + character n-gram `Detector`, `Layout` (`UCKeyTranslate`), structural code/URL/flag guards, back-sweep.
- `core.swift` — keystroke ring buffer (80 keys in RAM only), auto-fix replacement via `CGEventTapPostEvent`, `Exceptions` file (`~/Library/Application Support/Retyper/Exceptions.txt`, auto-reloaded on mtime change).
- `manual.swift`, `cycle.swift` — forced Retype key (default `⌥⌥`, stored as `retypeKey`/`retypeMods` in defaults) and cycle through the installed languages (the other script's best reading first, then the rest by score, then back as typed), AX selection fallback.
- `remote.swift` — remote desktops and virtual machines, by bundle id: while one is in front the keys pass untouched. No setting.
- `tty.swift` — terminal password-prompt (`ECHO` off + `ICANON` on) and busy-tty guard across macOS terminals.
- `data/{en,ru,uk}.{words,ngram}` — language models packed with LZFSE into `Contents/Resources/data/`.

## Build

- `./build` — ad-hoc signed `Retyper.app` (`-target arm64-apple-macos13.0`, LSUIElement). Works with Command Line Tools alone (`iconutil` fallback); full Xcode for `Assets.car` (required when `SIGN_ID` is set). `VERSION=… FEED=… ./build` only for a local update test; `TRACE=1` logs decisions to stderr (never signed with Developer ID).
- Release: `~/.local/share/signing/release .` (Developer ID, notarised DMG, `appcast.xml` for `releases/latest/download/appcast.xml` of this repo).

## Invariants

- **Privacy**: never logs keystrokes or writes anything outside `Exceptions.txt`, its defaults and Sparkle's update downloads; where an app gives no selection through Accessibility it copies it with ⌘C and puts the clipboard back; skips Secure Input and terminal password prompts.
- **No window, ever**: no NSWindow/NSAlert code; with no command it just runs in the background; unknown `--flags` exit 1.
- **Same bundle id as the windowed Retyper** (`com.geragaraza.sourcekey`, the name before 0.1.1): settings, Exceptions and the Accessibility grant carry over; the two are alternatives (cask `conflicts_with`), never installed together. `CFBundleName` is `Retyper`.
- **Settings never written for Sparkle**: automatic updates come from Info.plist only, so the windowed edition, sharing the defaults domain, stays asking.
- **Not in /Applications**: installed where Spotlight does not index apps (Homebrew's Caskroom, `~/.local`), shown in Login Items by its name and icon. An ad-hoc rebuild needs Accessibility granted again.
