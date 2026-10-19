# voz — agent handoff

You are picking up **voz**, a tiny Windows mic processor. Read this file, then `PLAN.md` (the source of truth: structs, signatures, thread model, budgets). The owner works plan-first: propose before you build anything non-trivial.

## What it is

Mic → DSP chain (high-pass → RNNoise → gate → EQ → compressor) → VB-Cable. Apps like Discord then pick "CABLE Output" as their mic. It's a lightweight replacement for Voicemeeter Banana's mic chain, with no bloat. One `voz.exe`, with no runtime and no installer, that lives in the tray.

## Owner and style (follow these)

- Douglas, an experienced systems programmer working in the Handmade Hero / data-oriented style: first principles, minimal abstraction, architecture before implementation.
- Wants **concise** communication. When offering choices, use the structured multiple-choice question tool, not open-ended questions.
- Language: **Odin**. `vendor:miniaudio` for audio, raw Win32 via `core:sys/windows`, and a custom-drawn WinUI 3-style UI (PLAN §8).
- Hard constraints: **low memory, low CPU, fast.** See PLAN §1 for budgets.

## Non-negotiables (from PLAN §1)

- Exactly two threads of ours: the UI thread (blocks in `GetMessageW`) and the miniaudio callback thread.
- **Zero heap allocations after init.** Fixed-size globals and fixed buffers, no heap strings.
- Audio thread: no allocation, locks, syscalls, logging, or `fmt`. No per-sample `pow`/`log`/`exp`. FTZ/DAZ set at the top of every callback (`dsp.flush_denormals`).
- Params cross threads through a lock-free triple buffer, with one atomic load per callback when nothing changed.
- Meters are relaxed atomics, read only while the window is visible. In the tray, voz has zero wakeups.
- Fixed format of 48 kHz mono f32, so miniaudio does no conversion in the hot path.

## Current state: v1 is feature-complete and builds on Windows

| Path | Status |
|---|---|
| `dsp/` | Done. Chain, params, RNNoise binding (`rnnoise.odin`), voice-activated gate, overload suspend. |
| `shared/exchange.odin` | Done. Triple buffer + meters. |
| `audio/audio.odin` | Done. Duplex device, enumeration, `reconcile()`, overload guard (rdtsc), FTZ/DAZ. |
| `config/` | Done. `%APPDATA%\voz\voz.ini`, debounced save, sanitize. |
| `ui/` | Done. Custom-drawn panel, tray, DPI, light/dark, meter. Portable parts render off Windows via `tools/snapshot`. |
| `vendor/rnnoise/` | RNNoise 0.2 (BSD-3). Build once: `vendor\rnnoise\build_rnnoise.bat` (finds MSVC via vswhere). |
| `tests/` | 17 offline tests (`odin test tests`), all passing. `chain_cost` logs CPU for noise and silence. |
| `shared/link*.odin` | Done (split phase 1). Meters and the param exchange live in the shared `Local\voz.link` block. |
| `settings/` | WinUI 3 settings app (C#, .NET 10, Windows App SDK 2.5). Shows live meters from the core; the controls aren't wired yet (phases 2–4). |

**Direction (owner-approved):** the core stays Odin and the settings UI becomes a separate native process: WinUI on Windows, the Odin UI on Linux. See PLAN §14. The current WinUI layout is a starting point, not the final design. `close_quits` defaults to on while debugging: closing the window exits voz.

Measured on the owner's machine (`-o:speed`, full chain with noise suppression): about 0.9% of a core on steady noise and 0.7% on silence. Without FTZ/DAZ, the silent tail after speech cost 10% (RNNoise's state decays into denormals).

## Build

```
vendor\rnnoise\build_rnnoise.bat      (once)
odin build . -out:voz.exe -o:speed -subsystem:windows -resource:ui/resources.rc
```

Requires VB-Cable installed on the test machine.

## Not verified yet

- PLAN §1 budgets in the running app: Task Manager working set, CPU while idle in the tray, and CPU with the window open.
- Long sessions: clock-drift glitches (PLAN §13).

## Open decisions (ask the owner, don't assume)

- Global hotkey for bypass/mute: the plumbing exists, but nothing is registered by default.
- Split phase 2 (params from the settings app): which process owns the config file while both run.
- Closing the device-change gaps in PLAN §13 with an `IMMNotificationClient`.
