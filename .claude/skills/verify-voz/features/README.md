# voz feature map

Each file covers one thing a user can do with voz, and how to prove it with `voz.py`.

## Rules for every feature

- `prove` holds the expected results. When a feature changes on purpose, change its check in `voz.py` in the same commit, and see the check fail on the old behaviour or a deliberate break.
- A feature file names the ways a user gets there, the command, and the traps. Don't copy expected output into it.
- Report a way in that `prove` doesn't drive as not verified. Don't count it as covered by another one.
- A new feature gets a file here, a line below, and a check in `voz.py`.

## Features

- [Window and tray](window.md): showing, hiding, closing, starting it twice.
- [Processing](processing.md): the Main page, Bypass and Mute.
- [EQ and Advanced](eq.md): the curve, the high-pass and the finer settings.
- [Settings and shortcuts](settings.md): recording a shortcut, Close to tray.
- [Config file](config-file.md): editing `voz.toml` while voz runs.
- [Sound](audio.md): what the chain does to the microphone, and Hear yourself.
