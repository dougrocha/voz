# Settings and shortcuts

The user records shortcuts for Bypass, Mute and Push to talk, and chooses whether closing hides voz or ends it.

## Sub-features

- `record`: click a row, press keys; Esc cancels, Backspace clears.
- `close-to-tray`: off means Close ends voz.
- `config`: opens `voz.toml` in the user's editor.

## How to get to it (user POV)

- The Settings tab.

## Driving it with voz.py

Preconditions: no voz is running.

- **Recording a key and Close to tray.** `python .claude/skills/verify-voz/voz.py prove settings`.
- **Combinations, letters that need Ctrl, and keys used twice.** The tests: `odin run tools/build -- test`.

## Gotchas

- Not driven: Config file, Open, which starts the user's editor, and Start with Windows, which only release builds have.
- A recorded shortcut is checked in `voz.toml`. That it works while another app is in front needs a person.
