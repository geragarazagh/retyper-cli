---
name: retyper-cli
description: "Sets up and drives Retyper's CLI edition (wrong-keyboard-layout fixer, en/ru/uk, no window) via retyper-cli: fix mistyped text like ghbdtn, Exceptions, the Retype key, Open at Login, start, stop, silent update. Use when installing, inspecting or configuring retyper-cli, converting wrong-layout strings, or when a Retyper with no window must be set from a terminal."
license: MIT
compatibility: "Apple silicon Mac with Retyper's CLI edition installed (brew install geragarazagh/tap/retyper-cli)."
---

# Retyper (CLI edition)

Retyper retypes a word typed in the wrong keyboard layout (`ghbdtn` → `привет`) as you type, and retypes the last word or a selection on its Retype key. The CLI edition has no window: every setting is a `retyper-cli` command, and updates install themselves silently. The system shows it as «Retyper» with its icon (Login Items, Accessibility, Activity Monitor). The windowed Retyper (`brew install geragarazagh/tap/retyper`) is the same app with a settings window; only one of the two is installed at a time.

## Locate the CLI

```sh
retyper-cli --help
```

If it is missing, install with `brew install geragarazagh/tap/retyper-cli`. If the windowed Retyper is installed, `retyper-cli` may be its smaller command line (no `retype-key`, `login`, `start`, `stop`, `update`): check `--help`.

## Set it up once

```sh
retyper-cli start          # runs in the background, nothing on screen
retyper-cli login on       # Open at Login; shows as «Retyper» in System Settings > General > Login Items
retyper-cli status --json  # version, running, watching, layouts, exceptions, retypeKey, openAtLogin
```

Retyper needs Accessibility: at its first start macOS asks; the user turns Retyper on in System Settings > Privacy & Security > Accessibility (on macOS 27 «Device Control and Data Access»). Until then it waits and starts working the moment the grant is given. `watching` in `status` says whether the running copy hears the keys, so whether it works. `terminalAccessibility` is the calling terminal's grant, not Retyper's.

## Commands

- `retyper-cli fix [--from en|ru|uk] [--to en|ru|uk] [TEXT... | -]`: convert text with Retyper's detector (auto word by word, or forced with both `--from` and `--to`); `-` or no text reads stdin (UTF-8 only); an unknown `--flag` and `--to` without `--from` are refused, `--` ends the flags. Only the keyboard layouts switched on in System Settings are used; with none for Russian or Ukrainian nothing can be fixed, and it says so.
- `retyper-cli exceptions list [--json] | add WORD... | remove WORD...`: words never fixed automatically (`~/Library/Application Support/Retyper/Exceptions.txt`, one lowercased word per line; the running app reloads it by itself). A pair `"jr → ок"` is the opposite, a word fixed at once; adding either removes the other. An undo by ⌘Z adds the word too, but not in a terminal running ssh, tmux or a script, where it may be part of a password: there it is remembered until Retyper quits; switching the layout back undoes a fix (and adds the word) only where the fix was a close call.
- `retyper-cli retype-key [KEY]`: show or set the Retype key. `option-twice` (default; `default` sets it back), `shift-twice`, `command-twice`, `control-twice`, `off`, or a shortcut with two modifiers (`ctrl+opt+r`, `⌃⌥R`; not ⇧⌘ with a letter apps use) or a function key (`f5`). The running app takes it at once. The language key (⌥Space or the system's own) also retypes the last word.
- `retyper-cli login on|off`: Open at Login. Run `login on` again after `brew upgrade --greedy`, which moves the app. If macOS asks for approval, the user turns Retyper on in System Settings > General > Login Items & Extensions.
- `retyper-cli start` / `retyper-cli stop`: start in the background / quit. `start` also prints `watching` (no: the Accessibility grant is missing, said on stderr, exit 0) and `openAtLogin`.
- `retyper-cli update`: check for an update now (Retyper must be running, else exit 1); a found one installs and Retyper restarts by itself. It also checks daily on its own.
- `retyper-cli status [--json]`, `--version`, `--help`. Unknown flags exit 1.

## Customizing & rebuilding from source

Clone `https://github.com/geragarazagh/retyper-cli`, read `AGENTS.md`, edit the Swift files, run `./build` (Xcode Command Line Tools are enough for an ad-hoc build; an ad-hoc build needs Accessibility granted again).
