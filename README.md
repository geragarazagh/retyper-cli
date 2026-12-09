<picture><source media="(prefers-color-scheme: dark)" srcset="docs/icon-github-dark.png"><img src="docs/icon-github.png" width="128" alt="Retyper icon"></picture>

# Retyper CLI

Keyboard layout fixer for Mac, with no window. A word typed in the wrong layout is retyped in the right one: ghbdtn becomes привет. Set once in a terminal; updates install themselves.

Apple silicon. The same app with a settings window: [Retyper](https://github.com/geragarazagh/retyper).

## Install

```sh
brew install geragarazagh/tap/retyper-cli
retyper-cli start
retyper-cli login on
```

Then turn Retyper on in System Settings > Privacy & Security > Accessibility. `retyper-cli --help` lists every command.
