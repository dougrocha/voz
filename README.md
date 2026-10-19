# voz

Tiny Windows mic processor: mic → high-pass → noise gate → EQ → compressor → VB-Cable.
Apps (Discord, OBS, …) pick **CABLE Output** as their microphone. A single `voz.exe` with no
runtime and no installer. It lives in the tray.

## Use

1. Install [VB-Cable](https://vb-audio.com/Cable/) (run the x64 setup as admin, reboot).
2. Run `voz.exe` (from PowerShell: `.\voz.exe`). The first launch opens the settings window; output auto-selects "CABLE Input".
3. In your apps, set the input device to **CABLE Output (VB-Audio Virtual Cable)**.

Settings live in `%APPDATA%\voz\voz.ini`. To start with Windows, put a shortcut to `voz.exe` in
`shell:startup`. Closing the window hides it to the tray; quit from the tray menu.

## Build

Needs Visual Studio Build Tools ("Desktop development with C++": `cl.exe`, `link.exe`, `rc.exe`, Windows SDK)
and [Odin](https://github.com/odin-lang/Odin/releases) on `PATH`. From any prompt in the repo:

```
vendor\rnnoise\build_rnnoise.bat      (once: builds the noise suppression library)
odin build . -out:voz.exe -o:speed -subsystem:windows -resource:ui/resources.rc
```

Noise suppression is [RNNoise](https://gitlab.xiph.org/xiph/rnnoise) 0.2 (BSD-3), built for AVX2 (Haswell / Zen
and newer). On older CPUs voz runs without it.

Offline DSP/config tests (any OS, after `sh vendor/rnnoise/build_rnnoise.sh`): `odin test tests`

UI preview off Windows (renders the real panel to PNG with stb_truetype; build the stb libs once with
`$ODIN_ROOT/vendor/stb/src/build_stb.sh`):

```
odin run tools/snapshot -o:speed -- <out_dir> <regular.ttf> <semibold.ttf> [scale]
```

Settings app (in progress, PLAN §14): `settings/` is a WinUI 3 frontend that talks to the running `voz.exe`
through shared memory. Needs the .NET 10 SDK:

```
dotnet build settings -p:Platform=x64
```

Closing the voz window quits voz for now (`close_quits = true`). Set `close_quits = false` in `voz.ini` to hide to
the tray instead.

Design and budgets: [PLAN.md](PLAN.md).
