# voz

A small Windows mic processor. Your mic goes through a high-pass filter, noise suppression, a gate, EQ, a
compressor and a limiter, then out to VB-Cable. Apps like Discord or OBS use CABLE Output as their microphone.

One `voz.exe` written in Odin, no installer. It sits in the tray, uses a few MB, and draws its own window. While
hidden it keeps no pixels and wakes once a minute to check the audio stream.

## Use

1. Install [VB-Cable](https://vb-audio.com/Cable/) (x64 setup as admin, then reboot).
2. Run `voz.exe`. Output defaults to CABLE Input. The exe isn't signed yet, so SmartScreen may warn the first time:
   choose More info, then Run anyway.
3. In your apps, pick CABLE Output (VB-Audio Virtual Cable) as the microphone.

Click the tray icon to show or hide the window. Closing the window quits voz; set `close_quits = false` under
`[app]` to keep it in the tray instead.

## Settings

Settings are in `voz.toml`, plain [TOML](https://toml.io) with a short note on each value:

- Windows: `%APPDATA%\voz\`
- Linux: `$XDG_CONFIG_HOME/voz/`, else `~/.config/voz/`
- macOS: `~/Library/Application Support/voz/`

Edits apply when you save, while voz runs. An older `voz.ini` in the same folder is read once and carried over.

## Shortcuts and mute

On the Shortcuts page, click a row and press keys to bind Bypass, Mute or Push to talk. Esc cancels, Backspace
clears. Typing keys need Ctrl, Alt or Win; F-keys, media keys and Pause work alone. Nothing is bound by default.
Bindings are saved under `[hotkeys]`, for example `toggle_bypass = "Ctrl+Shift+B"`.

Mute is in the Shortcuts page header and the tray menu, and always starts off. With Push to talk bound, the output
stays muted except while the key is held. Mute wins over it.

## Hear yourself

The Monitor page plays what VB-Cable gets, about 20 ms late, on a second output. Use headphones: speakers feed back
into the mic. voz won't monitor into VB-Cable or onto its own output. If the monitor device fails, only the monitor
stops. Saved under `[monitor]`.

## Start with Windows

In the tray menu, off by default. It adds a `voz` value to `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`
that starts voz in the tray (`--tray`), and removes it when turned off. Only release builds made with
`-define:VOZ_SHIP=true` and without `-debug` can do this; other builds grey the item out and never touch the
registry.

## Build

Needs Visual Studio Build Tools (Desktop development with C++: `cl.exe`, `link.exe`, `rc.exe`, Windows SDK) and
[Odin](https://github.com/odin-lang/Odin/releases) on `PATH`.

```
vendor\rnnoise\build_rnnoise.bat
odin run . -out:voz.exe -o:speed -subsystem:windows -resource:ui/resources.rc
```

The first line builds the noise suppression library, once. `odin run` deletes `voz.exe` when voz exits; add
`-keep-executable`, or use `odin build` with the same flags. A release build, the only kind that can register
Start with Windows, adds `-define:VOZ_SHIP=true`.

Tests (any OS, after `sh vendor/rnnoise/build_rnnoise.sh`): `odin test tests`

Noise suppression is [RNNoise](https://gitlab.xiph.org/xiph/rnnoise) 0.2 (BSD-3), built for AVX2 (Haswell, Zen and
newer). Older CPUs run without it.

The panel in `ui/` is platform-neutral: it renders into a pixel buffer with the system UI font (Segoe UI Variable on Windows 11), and
draws its own title bar. `ui/ui_windows.odin` hosts it on Windows; Linux will get a
Wayland host. To render the window to PNGs:

```
odin run tools/snapshot -o:speed -- <out_dir> [scale]
```

To compare two folders of those PNGs pixel for pixel, and to time the DSP chain, the UI and startup:

```
odin run tools/pixdiff -o:speed -- <dir_a> <dir_b>
odin run tools/bench -o:speed
```

`bench dump <file>` writes the chain's output for a fixed input and `bench check <file>` compares another
build against it, bit for bit.

## License

voz is MIT licensed; see [LICENSE](LICENSE). It includes [RNNoise](vendor/rnnoise/COPYING) (BSD), miniaudio
and stb_truetype. VB-Cable is a separate product from VB-Audio and is not included.
