# Config file

Everything voz remembers is in `voz.toml`. An edit applies when the user saves it, while voz runs.

## Sub-features

- `reload`: a saved edit shows in the open window.
- `garbled`: a file that can't be read changes nothing.
- `write`: the next change writes the whole file, and keeps the edit.

## How to get to it (user POV)

- Settings, Config file, Open, or `%APPDATA%\voz\voz.toml`.

## Driving it with voz.py

Preconditions: no voz is running.

- **All of it.** `python .claude/skills/verify-voz/voz.py prove config-file`.
- **Reading an old `voz.ini`, bad values and limits.** The tests: `odin run tools/build -- test`.

## Gotchas

- `VOZ_CONFIG_DIR` points voz at the drive's own folder. Never start voz without it: it would change the user's settings.
- Leaving push to talk out of an edited file opens the microphone. Keep `SAFE_CONFIG` in every file you write.
