# voz

A small Windows mic processor. Your mic goes through a high-pass filter, noise suppression, a gate, EQ, a
compressor and a limiter, then out to VB-Cable. Apps like Discord or OBS use CABLE Output as their microphone.

One `voz.exe` written in Odin, no installer. It sits in the tray, uses a few MB, and wakes once a minute there to
check the audio stream. The window is drawn with [veil](https://github.com/dougrocha/veil) on the GPU and needs a
driver with Vulkan 1.3. It runs as a second `voz.exe` process that ends 15 seconds after you hide it.

## Use

1. Install [VB-Cable](https://vb-audio.com/Cable/) (x64 setup as admin, then reboot).
2. Run `voz.exe`. Output defaults to CABLE Input. The exe isn't signed yet, so SmartScreen may warn the first time:
   choose More info, then Run anyway.
3. In your apps, pick CABLE Output (VB-Audio Virtual Cable) as the microphone.

Click the tray icon to show or hide the window. Closing the window quits voz, unless you turn on
Close to tray in Settings.

## Settings

Settings are in `voz.toml`, plain [TOML](https://toml.io) with a short note on each value:

- Windows: `%APPDATA%\voz\`
- Linux: `$XDG_CONFIG_HOME/voz/`, else `~/.config/voz/`
- macOS: `~/Library/Application Support/voz/`

Edits apply when you save, while voz runs. An older `voz.ini` in the same folder is read once and carried over.

## Shortcuts and mute

On the Settings page, click a row and press keys to bind Bypass, Mute or Push to talk. Esc cancels, Backspace
clears. Typing keys need Ctrl, Alt or Win; F-keys, media keys and Pause work alone. Nothing is bound by default.
Bindings are saved under `[hotkeys]`, for example `toggle_bypass = "Ctrl+Shift+B"`.

Mute is in the title bar and the tray menu, and starts off. If `voz.toml` is there at start but no setting can be
read from it, voz starts muted with its window open, since push to talk may have been bound. With Push to talk
bound, the output stays muted except while the key is held. Mute wins over it.

## Hear yourself

On the Main page. Plays what VB-Cable gets, about 20 ms late, on a second output. Use headphones: speakers feed
back into the mic. voz won't monitor into VB-Cable or onto its own output. Saved under `[monitor]`.

## Start with Windows

On the Settings page and in the tray menu, off by default, in release builds only. It starts voz in the tray.

## Build

Needs Visual Studio Build Tools (Desktop development with C++: `cl.exe`, `link.exe`, `rc.exe`, Windows SDK) and
[Odin](https://github.com/odin-lang/Odin/releases) dev-2026-11 or newer on `PATH`, and
[veil](https://github.com/dougrocha/veil) cloned to `../veil`.

```
odin run tools/build -- run
```

Leave out `run` to list the rest: a release `voz.exe`, tests, a PNG of every page, and timings. Tests that don't
need veil also run on other systems, after `sh vendor/rnnoise/build_rnnoise.sh`, with `odin test tests`.

Noise suppression is [RNNoise](https://gitlab.xiph.org/xiph/rnnoise) 0.2 (BSD-3), built for AVX2 (Haswell, Zen and
newer). Older CPUs run without it.

## License

voz is MIT licensed; see [LICENSE](LICENSE). It includes [RNNoise](vendor/rnnoise/COPYING) (BSD), miniaudio,
veil and [Vulkan Memory Allocator](vendor/vma/LICENSE.txt) (MIT). VB-Cable is a separate product from VB-Audio and
is not included.
