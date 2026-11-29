# voz

Tiny Windows mic processor: mic → high-pass → noise suppression → noise gate → EQ → compressor → VB-Cable.
Apps (Discord, OBS, …) pick **CABLE Output** as their microphone.

One `voz.exe` (Odin), no installer. It lives in the tray and uses a few MB. While idle it only wakes once a minute to check that the audio stream is still alive.
The window is drawn by voz itself (`ui/`), and it keeps no pixels around while hidden.

## Use

1. Install [VB-Cable](https://vb-audio.com/Cable/) (run the x64 setup as admin, reboot).
2. Run `voz.exe` (from PowerShell: `.\voz.exe`). It opens the voz window; output auto-selects "CABLE Input".
3. In your apps, set the input device to **CABLE Output (VB-Audio Virtual Cable)**.

Click the tray icon to show or hide the window. Settings live in `voz.toml` (plain [TOML](https://toml.io), with a note on each value) in your OS's usual place: `%APPDATA%\voz\` on Windows (Roaming),
`$XDG_CONFIG_HOME/voz/` or `~/.config/voz/` on Linux, `~/Library/Application Support/voz/` on macOS. An older `voz.ini` there is read once and carried over.
Edits to `voz.toml` apply as soon as you save, while voz runs.

**Start with Windows** is in the tray menu and off until you turn it on. It adds a `voz` entry to
`HKCU\Software\Microsoft\Windows\CurrentVersion\Run` that starts voz in the tray (`--tray`); turning it off removes the entry. Only
release builds made with `-define:VOZ_SHIP=true` (and without `-debug`) can do this. Dev builds, `odin run`,
debug builds and `odin test` show the item greyed out and never touch the registry.

**Mute** is on the Shortcuts page and in the tray menu. It silences what voz sends out (the OUT meter goes dark) and
always starts off: voz never comes back muted after a restart.

**Shortcuts:** on the Shortcuts page, click a row and press the keys: Bypass, Mute, and Push to talk. Esc cancels,
Backspace clears. Letters, digits and other typing keys need Ctrl, Alt or Win (Shift alone would type a capital);
F-keys, media keys and Pause can be used alone. Nothing is bound until you choose. While **Push to talk** is set, the
output stays muted except while you hold its key; the Mute switch wins over it. A shortcut another app already owns
is marked on its row. They are saved under `[hotkeys]` in `voz.toml` (`toggle_bypass`, `toggle_mute`, `push_to_talk`,
e.g. `"Ctrl+Shift+B"`; modifiers Ctrl, Shift, Alt, Super/Win; keys A-Z, 0-9, F1-F24, Space, PageUp, MediaPlayPause, ...).

**Hear yourself:** the Monitor page plays your processed voice (exactly what VB-Cable gets, about 20 ms late) on a
second output, e.g. headphones, while you tune. It's off until you turn it on, and saved under `[monitor]` in `voz.toml`
(`on`, `device`, `volume_db`). Use headphones: on speakers the mic picks the sound back up. voz won't monitor into
VB-Cable or onto its own output, and if the monitor device is missing or fails, only the monitor stops.

For now, closing the voz window quits voz (`close_quits = true`) and voz opens the window on start
(`start_minimized = false`). Set `close_quits = false` under `[app]` in `voz.toml` to keep voz running in the tray instead.

## Build

Needs Visual Studio Build Tools ("Desktop development with C++": `cl.exe`, `link.exe`, `rc.exe`, Windows SDK)
and [Odin](https://github.com/odin-lang/Odin/releases) on `PATH`. From the repo:

```
vendor\rnnoise\build_rnnoise.bat      (once: builds the noise suppression library)
odin run . -out:voz.exe -o:speed -subsystem:windows -resource:ui/resources.rc
```

`odin run` builds `voz.exe` and starts it, which opens the voz window. It deletes `voz.exe` when voz exits;
add `-keep-executable` to keep it, or use `odin build` with the same flags to build without running.

A release build to ship, the only kind that can register Start with Windows:
`odin build . -out:voz.exe -o:speed -subsystem:windows -resource:ui/resources.rc -define:VOZ_SHIP=true`

Noise suppression is [RNNoise](https://gitlab.xiph.org/xiph/rnnoise) 0.2 (BSD-3), built for AVX2 (Haswell / Zen
and newer). On older CPUs voz runs without it.

Offline DSP/config tests (any OS, after `sh vendor/rnnoise/build_rnnoise.sh`): `odin test tests`

The panel in `ui/` is platform-neutral: it renders into a pixel buffer with its own font (Geist, compiled in,
[OFL](ui/fonts/OFL.txt)) and draws its own title bar. `ui/ui_windows.odin` hosts it on Windows; Linux will get a
Wayland host. To render the window to PNGs for design review (any OS):

```
odin run tools/snapshot -o:speed -- <out_dir> [scale]
```
