# Processing

The Main page switches each step of the sound chain and sets its strength. Bypass and Mute sit in the title bar on every page.

## Sub-features

- `bypass`: sends the microphone unprocessed; saved.
- `mute`: sends silence; never saved.
- `steps`: switches and sliders; saved.

## How to get to it (user POV)

- The Main page, which opens first, and the title bar.

## Driving it with voz.py

Preconditions: no voz is running.

- **All of it.** `python .claude/skills/verify-voz/voz.py prove processing`. It checks the buttons in the window and the values in `voz.toml`.

## Gotchas

- Not driven: picking a microphone or an output, and Hear yourself, because they would use the user's devices. `pictures` draws the lists with made-up devices.
- `voz.toml` is written a moment after the last change. Wait with `saves`, not with a pause.
