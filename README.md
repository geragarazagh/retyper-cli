<picture><source media="(prefers-color-scheme: dark)" srcset="docs/icon-github-dark.png"><img src="docs/icon-github.png" width="128" alt="Retyper icon"></picture>

# Retyper CLI

Keyboard layout fixer for Mac without a window, set from the command line by a person or an agent: ghbdtn becomes привет, in English, Russian and Ukrainian.

Apple silicon.

## Install

```sh
brew install geragarazagh/tap/retyper-cli
retyper-cli start
retyper-cli login on
```

Or download [`Retyper.dmg`](https://github.com/geragarazagh/retyper-cli/releases/latest/download/Retyper.dmg); the command is then `/Applications/Retyper.app/Contents/MacOS/Retyper`.

Then turn Retyper on in System Settings > Privacy & Security > Accessibility (Device Control and Data Access on newer versions of macOS).

## Commands

```text
Usage: retyper-cli fix [--from en|ru|uk] [--to en|ru|uk] [TEXT... | -]
       retyper-cli exceptions list [--json]
       retyper-cli exceptions add WORD...
       retyper-cli exceptions remove WORD...
       retyper-cli retype-key [KEY]     shows or sets the Retype key: option-twice (default), shift-twice,
                                        command-twice, control-twice, off, or a shortcut such as ctrl+opt+r
       retyper-cli login on|off         turns Open at Login on or off
       retyper-cli start | stop         starts Retyper in the background / quits it
       retyper-cli update               checks for an update now and installs it silently
       retyper-cli status [--json]
       retyper-cli --version | --help
```

The same app with its window: [Retyper](https://github.com/geragarazagh/retyper).
