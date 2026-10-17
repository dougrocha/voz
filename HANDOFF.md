# voz — agent handoff

You are picking up **voz**, a tiny Windows mic processor. Read this file, then `PLAN.md` (the full design: structs, signatures, thread model, budgets). Don't start coding until the owner confirms the plan. He works plan-first.

## What it is

Mic → DSP chain (high-pass → noise gate → EQ → compressor) → VB-Cable. Apps like Discord then pick "CABLE Output" as their mic. It's a lightweight replacement for Voicemeeter Banana's mic chain, with no bloat.

## Repo

- `github.com/dougrocha/voz`: **private and completely empty** (no README, .gitignore, or license). Make the first commit from the files in this bundle.

## Owner and style (follow these)

- Douglas, an experienced systems programmer working in the Handmade Hero / data-oriented style: first principles, minimal abstraction, architecture before implementation.
- Wants **concise** communication. When offering choices, use the structured multiple-choice question tool, not open-ended questions.
- Language: **Odin** (chosen over C-style C++). Use `vendor:miniaudio` for audio, raw Win32 via `core:sys/windows` for UI, and the native Windows look (Common Controls v6 manifest).
- Hard constraints: **low memory, low CPU, fast.** See PLAN §1 for budgets.

## Non-negotiables (from PLAN §1)

- Exactly two threads: the UI thread (blocks in `GetMessageW`) and the miniaudio callback thread.
- **Zero heap allocations after init.** Fixed-size globals and fixed buffers, no heap strings.
- Audio thread: no allocation, locks, syscalls, logging, or `fmt`. No per-sample `pow`/`log`/`exp`.
- Params cross threads through a lock-free triple buffer, with one atomic load per callback when nothing changed.
- Meters are relaxed atomics, read only while the window is visible. In the tray, voz has zero wakeups.
- Fixed format of 48 kHz mono f32, so miniaudio does no conversion in the hot path.

## Current state

| Path | Status |
|---|---|
| `PLAN.md` | Design complete: types, signatures, data flow. Source of truth. |
| `dsp/dsp.odin` | **Draft implemented, never compiled.** PLAN §10 perf pass already applied: stage-per-loop block processing, compressor gain computed per 32-sample sub-block and interpolated, per-block denormal flush, precomputed linear gains. |
| `dsp/params.odin` | **Draft, never compiled.** `Params`, `params_default`, `chain_apply_params` (rebuilds coefs without resetting state), `chain_init`. |
| `shared/exchange.odin` | **Draft, never compiled.** Triple buffer + meters (peak-hold via CAS max). |
| `audio/`, `config/`, `ui/`, `main.odin`, `ui/resources.rc` | **Not started.** Signatures are in PLAN §6–§9. |

None of the drafts have been built: the previous environment couldn't download Odin. The first job when building is `odin check . -target:windows_amd64`, then fixing whatever breaks.

## Things to verify before trusting the drafts

- `vendor:miniaudio` binding names: the context type (likely `ma.context_type`), `device_config` field names, `data_proc` / `notification_proc` signatures, and the `.duplex`, `.f32`, `.low_latency` enum spellings.
- `core:sync` atomic proc names and the `Atomic_Memory_Order` member spellings (`.Acquire`, `.Acq_Rel`, `.Relaxed`, `.Release`).
- Whether `core:sys/windows` exposes `NOTIFYICONDATAW`, `Shell_NotifyIconW`, `InitCommonControlsEx`, trackbar/progress messages, and popup-menu APIs. If any are missing, declare them locally in `package ui` with a `foreign import`.
- Use Win32 file APIs (`CreateFileW`/`ReadFile`/`WriteFile`) for config, not `core:os`, whose API is in flux.

## Suggested order (once the owner approves)

1. Commit the bundle as-is (initial commit).
2. Get `dsp` + `shared` compiling. Write a tiny offline test that runs a sine/noise buffer through `chain_process` and checks the output stays in range with no NaNs.
3. `audio/`: duplex device, enumeration into fixed `Device_List`, device-lost → `PostMessageW` to the UI.
4. `config/`: key=value at `%APPDATA%\voz\voz.ini`, saved 1 s after the last edit (debounced).
5. `ui/` + `main.odin`: tray icon, hidden settings window, trackbars/checkboxes/combos/progress-bar meters, 30 Hz meter timer only while visible.
6. Measure against PLAN §1 budgets (Task Manager working set, CPU while idle in the tray).

## Build

```
odin build . -out:voz.exe -o:speed -subsystem:windows -resource:ui/resources.rc
```

Requires VB-Cable installed on the test machine.

## Open decisions (ask the owner, don't assume)

- Mono vs stereo output.
- RNNoise as an optional stage.
- Global hotkey for bypass/mute.
