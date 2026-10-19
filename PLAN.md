# voz — design plan

A tiny Windows mic processor: mic → DSP chain → VB-Cable. Odin, `vendor:miniaudio`, raw Win32.
No implementation here — types, signatures, data flow, and the performance rules every body must obey.

---

## 1. Goals and budgets

| Budget | Target | How |
|---|---|---|
| Idle CPU (window hidden) | ~0% outside the audio callback | No timers, no polling; UI thread blocks in `GetMessageW` |
| Audio CPU | < 0.5% of one core without noise suppression; ~1% with it (11700K-class) | Block processing, coefficients only on change, no transcendentals per sample. RNNoise is the one heavy stage: ~1.5% of a 2.1 GHz Xeon vCPU. Full chain on the dev desktop: ~0.9% on noise, ~0.7% on silence (measured, FTZ/DAZ on). |
| Heap after init | **0 allocations** | All state in fixed-size globals; `context.allocator` set to a panic allocator after `init` in debug builds |
| Working set | a few MB (mostly OS + miniaudio) | No GUI framework, no runtime asset loading |
| Latency | ~10–20 ms, +20 ms with noise suppression | 48 kHz, small fixed period, shared-mode WASAPI; RNNoise: 10 ms window overlap + 1 frame lookahead |
| Binary | ~2 MB | `-o:speed`; RNNoise weights are 1.4 MB (int8) of it |

**Hard rules for the audio thread**
- No allocation, no locks, no syscalls, no logging, no `fmt`.
- No `pow`/`log10`/`exp` per sample. Gains computed once per block or via cheap approximations.
- Reads parameters with one atomic load per callback; recomputes coefficients only when the generation counter changes.
- Never touches Win32 or the config file.

---

## 2. System view

```
 UI thread (Win32)                 shared, lock-free               audio thread (miniaudio)
 ┌──────────────────┐   publish   ┌──────────────────┐  acquire   ┌──────────────────┐
 │ tray + window    │ ──────────► │ Param_Exchange   │ ─────────► │ audio callback   │
 │ GetMessageW loop │             │ triple buffer    │            │ mic in, cable out│
 └────────┬─────────┘             └──────────────────┘            └────────┬─────────┘
   load/save                      ┌──────────────────┐   write             │ process block
 ┌────────┴─────────┐   read      │ Meters           │ ◄───────── ┌────────┴─────────┐
 │ config file      │ ◄────────── │ relaxed atomics  │            │ dsp.Chain        │
 └──────────────────┘ (only when  └──────────────────┘            └──────────────────┘
                       visible)
```

Two threads only. The UI owns `Params` (plain values in user units). The audio thread owns `dsp.Chain` (coefficients plus filter state). The only things crossing threads are the param exchange and the meters.

---

## 3. Packages

```
voz/
  main.odin            entry point, wiring, lifetime
  dsp/dsp.odin         Chain, filters, gate, compressor   (exists — needs the perf pass in §9)
  dsp/params.odin      Params (user units) → Chain (coefficients)
  shared/exchange.odin Param_Exchange, Meters
  audio/audio.odin     miniaudio device, enumeration, callback
  config/config.odin   load/save key=value file
  ui/ui.odin           window, tray, controls, message loop
  ui/resources.rc      icon + Common Controls v6 manifest (native look)
```

---

## 4. dsp — params and chain

```odin
package dsp

SAMPLE_RATE :: 48_000
MAX_BLOCK   :: 1024          // largest frames-per-callback we accept
EQ_BANDS    :: 4

EQ_Kind :: enum u8 { Off, Peaking, Low_Shelf, High_Shelf }

EQ_Band :: struct {
	kind:    EQ_Kind,
	freq_hz: f32,
	q:       f32,
	gain_db: f32,
}

// User-facing values. Plain data, copied by value, ~100 bytes.
Params :: struct {
	bypass:          bool,
	input_gain_db:   f32,

	highpass_on:     bool,
	highpass_hz:     f32,

	gate_on:         bool,
	gate_thresh_db:  f32,
	gate_floor_db:   f32,
	gate_attack_ms:  f32,
	gate_hold_ms:    f32,
	gate_release_ms: f32,

	eq:              [EQ_BANDS]EQ_Band,

	comp_on:         bool,
	comp_thresh_db:  f32,
	comp_ratio:      f32,
	comp_attack_ms:  f32,
	comp_release_ms: f32,
	comp_makeup_db:  f32,

	output_gain_db:  f32,
}

params_default :: proc() -> Params

// Recompute coefficients from Params WITHOUT resetting filter state (no clicks).
// Called on the audio thread only when the generation changes — never per block otherwise.
chain_apply_params :: proc(ch: ^Chain, p: ^Params, fs: f32)

chain_reset_state  :: proc(ch: ^Chain)                       // zero z1/z2, envelopes (device restart)
chain_process      :: proc(ch: ^Chain, block: []f32)        // in place, mono, len <= MAX_BLOCK

// Detector values for meters, updated once per block (not per sample).
Chain_Stats :: struct { in_peak, out_peak, gate_gain, comp_gr_db: f32 }
chain_stats :: proc(ch: ^Chain) -> Chain_Stats
```

`Chain` keeps its existing shape (Biquad, Gate, Compressor, fixed `[EQ_BANDS]Biquad`) plus per-stage `on` flags and precomputed linear gains.

---

## 5. shared — crossing threads without locks

```odin
package shared

// Triple buffer: writer never blocks, reader always gets the latest complete snapshot.
// Three slots + one atomic u32 packing (back index, dirty bit).
Param_Exchange :: struct {
	slots:      [3]dsp.Params,
	state:      u32,    // atomic: bits 0-1 back index, bit 2 = new data
	write_idx:  u32,    // owned by UI thread
	read_idx:   u32,    // owned by audio thread
}

exchange_init    :: proc(x: ^Param_Exchange, initial: dsp.Params)
exchange_publish :: proc(x: ^Param_Exchange, p: dsp.Params)          // UI thread
exchange_acquire :: proc(x: ^Param_Exchange) -> (p: ^dsp.Params, changed: bool) // audio thread, 1 atomic op

// Audio writes, UI reads. Relaxed atomics, f32 stored as u32 bits. Tearing between fields is harmless.
Meters :: struct {
	in_peak:    u32,
	out_peak:   u32,
	gate_gain:  u32,
	comp_gr_db: u32,
	xruns:      u32,     // count of over/underruns, for diagnostics
}

meters_store :: proc(m: ^Meters, s: dsp.Chain_Stats)     // audio thread, once per block
meters_load  :: proc(m: ^Meters) -> dsp.Chain_Stats      // UI thread, only while window visible
```

---

## 6. audio — miniaudio duplex device

```odin
package audio

import ma "vendor:miniaudio"

MAX_DEVICES :: 32

Device_Info :: struct {
	id:      ma.device_id,
	name:    [256]u8,        // fixed, no heap strings
	name_len: u8,
	is_default: bool,
}

Device_List :: struct {
	capture:  [MAX_DEVICES]Device_Info, capture_count:  int,
	playback: [MAX_DEVICES]Device_Info, playback_count: int,
}

Engine_State :: enum u8 { Stopped, Running, Device_Lost }

Engine :: struct {
	ctx:       ma.context_type,
	device:    ma.device,
	state:     Engine_State,       // atomic, read by UI
	chain:     dsp.Chain,          // owned by audio thread
	exchange:  ^shared.Param_Exchange,
	meters:    ^shared.Meters,
	ui_notify: proc "c" (),        // posts a message to the UI thread on device loss
}

engine_init       :: proc(e: ^Engine, x: ^shared.Param_Exchange, m: ^shared.Meters) -> bool
engine_shutdown   :: proc(e: ^Engine)
engine_enumerate  :: proc(e: ^Engine, out: ^Device_List) -> bool      // UI thread, on demand only
engine_start      :: proc(e: ^Engine, capture, playback: ^ma.device_id, period_frames: u32) -> bool
engine_stop       :: proc(e: ^Engine)

// miniaudio callbacks
@(private) data_callback         :: proc "c" (dev: ^ma.device, out, input: rawptr, frames: u32)
@(private) notification_callback :: proc "c" (n: ^ma.device_notification)
```

**Device config:** duplex, `f32`, 1 channel capture, 1 channel playback (VB-Cable upmixes), 48 kHz,
`performanceProfile = low_latency`, `noPreSilencedOutputBuffer = true`, `noClip = true` (the chain already clamps).
Fixed format so miniaudio does no resampling or conversion in the hot path.

**Callback outline (comments only):**
1. `exchange_acquire` → if changed, `chain_apply_params`.
2. Copy `input` → `out` (same buffer layout, mono f32).
3. `chain_process(out[:frames])`.
4. `meters_store(chain_stats)`.

---

## 7. config — plain text, read once, written on change

```odin
package config

Device_Choice :: struct {
	capture_name:  [256]u8, capture_len:  u8,   // match by name; IDs aren't stable across reboots
	playback_name: [256]u8, playback_len: u8,
}

Config :: struct {
	params:  dsp.Params,
	devices: Device_Choice,
	start_minimized: bool,
}

config_path :: proc(buf: []u8) -> string              // %APPDATA%\voz\voz.ini
config_load :: proc(path: string, out: ^Config) -> bool   // fixed 8 KB stack buffer, no heap
config_save :: proc(path: string, c: ^Config) -> bool     // debounced: UI saves 1 s after last edit
```

Format: `key = value` lines, unknown keys ignored, missing keys keep defaults.

---

## 8. ui: custom-drawn, WinUI 3 style

Native common controls were replaced by our own Fluent-style UI (v2). Everything inside the window is drawn by us, on the CPU, into one 32-bit DIB that is `BitBlt`ed on `WM_PAINT`. No GPU, no frameworks. The tray icon and its menu stay native.

| File | Portable | Role |
|---|---|---|
| `ui/draw.odin` | yes | `Canvas` (BGRA), antialiased shapes by signed-distance coverage: rounded rects, borders, shadows, lines, chevrons, hatch. Solid interiors are plain stores; borders scan only near their edges. |
| `ui/text.odin` | yes | Glyph cache: a fixed 512² 8-bit atlas plus an open-addressed table. Glyphs are rasterized on first use and shelf-packed; the cache resets when full and on DPI change. |
| `ui/font_windows.odin` | Windows | GDI `GetGlyphOutlineW` (GGO_GRAY8) into our scratch buffer: hinted Segoe UI Variable (falling back to Segoe UI), with real Semibold. No allocation. |
| `ui/font_stb.odin` | off-Windows | stb_truetype backend, used only by `tools/snapshot`. |
| `ui/widgets.odin` | yes | Theme tokens (light and dark) and immediate-mode widgets: slider, ToggleSwitch, dropdown, list popup, nav card, back header. |
| `ui/panel.odin` | yes | The voz window: the level meter on the left, and Main or Advanced pages on the right. |
| `ui/ui_windows.odin` | Windows | Window, DIB, mouse input, DPI, theme, tray, device reconcile, save, hotkeys. |

**Meter:**
- **Bars:** the main bar is the input level, with a fast attack, a fall of about 24 dB/s, and a 1 s peak-hold tick. The bar is red above the compressor threshold and dimmed below the gate threshold. A thin accent bar shows the output level, and a red bar from the top shows gain reduction.
- **Thresholds:** a red compressor line and an amber gate line, each with a value pill. Drag one (in 0.5 dB steps) or use the mouse wheel to set that threshold directly.

**Theme:**
- Light or dark follows `AppsUseLightTheme`. The accent comes from `AccentPalette` (Light2 on dark, Dark1 on light).
- The title bar goes dark via `DWMWA_USE_IMMERSIVE_DARK_MODE`, and its colour matches the background via `DWMWA_CAPTION_COLOR`.
- Changes are picked up live on `WM_SETTINGCHANGE("ImmersiveColorSet")` and `WM_DWMCOLORIZATIONCOLORCHANGED`.

**Repaint policy:**
- **Input:** a full frame on mouse and wheel events.
- **Meter tick:** 30 Hz, only while the window is visible, redrawing just the meter card's clip rect.
- **Hidden:** no timer runs and the DIB is freed, so hidden in the tray means zero wakeups and no pixel memory.

**Measured on Linux, `-o:speed`:**

| Scale | Full frame | Meter tick |
|---|---|---|
| 100% | 0.5 ms | 0.15 ms |
| 150% | 1.1 ms | 0.28 ms |
| 200% | 1.8 ms | 0.40 ms (about 1.2% of a core while visible) |

**Preview:** `tools/snapshot` renders the real panel to PNG off Windows. It is how the UI gets reviewed without a Windows machine.

**Future option:** GPU-accelerated UI via veil (dougrocha/veil#44) once that has a 2D renderer. It isn't used now because a GPU device and driver cost tens of MB of working set, which a settings window doesn't justify.

## 9. main — lifetime

```odin
package main

// All long-lived state is global and fixed-size. Nothing is heap allocated after init.
g_exchange: shared.Param_Exchange
g_meters:   shared.Meters
g_engine:   audio.Engine
g_app:      ui.App

main :: proc()
// 1. config_load (or defaults)
// 2. exchange_init(params)
// 3. engine_init → enumerate → match devices by name → engine_start
// 4. ui_init (hidden unless !start_minimized) → ui_run
// 5. engine_stop, config_save, ui_shutdown, engine_shutdown
```

---

## 10. DSP perf pass (applied in the draft dsp.odin)

The current DSP is correct but does too much math per sample:

| Hotspot | Fix |
|---|---|
| Compressor calls `log10` + `pow` every sample | Detect in linear domain with a one-pole envelope; compute gain in dB once per **sub-block** (e.g. 32 samples) and linearly interpolate the gain across it |
| `db_to_lin(output_db)` per call | Precompute linear gains in `chain_apply_params` |
| Gate branch per sample | Keep, it's cheap; optionally evaluate target per sub-block |
| Biquad cascade | Fine as is (5 mul/4 add per stage); disabled bands skipped by `eq_count`, not branched |
| Denormals | `dsp.flush_denormals` sets FTZ/DAZ in MXCSR at the top of every callback. Our stages also flush their state per block, but RNNoise's C code doesn't: without FTZ/DAZ its silent tail after speech measured 10% of a core instead of 0.7% |

Rough cost after the pass: about 30 multiply-adds per sample × 48k ≈ 1.5 M flops/s. That's negligible.

---

## 11. Build

```
odin build . -out:voz.exe -o:speed -subsystem:windows -resource:ui/resources.rc
```

## 12. Decisions

- **Output:** mono. VB-Cable presents it to apps.
- **Output route:** VB-Cable, permanently. voz should stay easy to download and share. A driver of our own would need Microsoft attestation signing (an EV certificate plus Partner Center) to load on other people's machines. If one gets written, it's a separate learning project (PortCls/WaveRT from the SysVAD sample, test-signed), not part of voz. `audio/` stays isolated regardless.
- **Noise suppression (RNNoise 0.2):** shipped. It's vendored C in `vendor/rnnoise` (BSD-3), built once with `build_rnnoise.bat` for AVX2+FMA. voz checks the CPU at startup and turns the stage off on CPUs without those features instead of crashing.
- **Voice-activated gate:** the gate opens only when RNNoise's voice probability passes a confidence threshold *and* the level is above the gate line. Hysteresis: it opens at the threshold and closes below half of it.
- **Hotkeys:** plumbing only in v1 (`Hotkey_Action` enum, `WM_HOTKEY` dispatch, config fields). Nothing is registered by default.

## 12a. Noise suppression design

- **Chain order:** input gain → high-pass → **RNNoise** → gate → EQ → compressor → output gain.
- **Frames:** RNNoise works on whole 480-sample frames (10 ms). Fixed-size callbacks of 480 make that a direct call with no FIFO; a block of any other length passes through untouched. Input is scaled to the int16 range and back.
- **Delay and strength:** the output lags by `NS_DELAY` = 960 samples (20 ms; measured, and confirmed in `denoise.c`). The dry path runs through an identical delay line, so the strength control is a phase-aligned dry/wet mix with no comb filtering. A test checks this sample-exactly.
- **Voice gate without suppression:** RNNoise still runs (mix 0) and the audio is delayed by the same 20 ms, so the VAD lines up with the audio and word onsets aren't clipped.
- **Turning on:** `rnnoise_init` runs on the audio thread when the stage switches on (a memset plus weight-pointer links, no allocation), so stale audio never leaks out.
- **Overload guard (like Krisp's):**
  - The callback times itself with the CPU cycle counter (`rdtsc`: one instruction, no syscall).
  - If processing exceeds 70% of real time for 8 callbacks in a row, `chain_suspend_ns` turns RNNoise off and the gate falls back to level-only.
  - The flag reaches the UI through `Meters`, which shows "paused: CPU overloaded".
  - It resumes only when the user toggles noise suppression (or the voice gate) back on.
- **UI:**
  - A noise suppression card on the main page: a toggle plus a strength percentage.
  - On the Advanced page: the "Voice-activated gate" toggle and its confidence slider.
  - A green "Voice" pill on the meter whenever RNNoise thinks you're talking.

## 13. Known caveats

- **Clock drift:** the mic and VB-Cable run on separate clocks. miniaudio's WASAPI duplex bridges them with a ring buffer and doesn't compensate, so expect an occasional glitch over long sessions. miniaudio doesn't report these to the callback, so `Meters.xruns` stays at 0 for now. Revisit only if it's audible. Real compensation would need separate capture and playback devices plus adaptive resampling, which means a third thread.
- **Sample rate:** "no conversion" holds only if Windows has both endpoints at 48 kHz. Otherwise miniaudio resamples in the callback (cheap linear SRC).
- **Device changes:** miniaudio's WASAPI auto-rerouting is **off**. Rerouting stops and restarts the device from a COM thread, which races our own stop/uninit. "Default mic" is resolved to an explicit device instead, and the UI runs `reconcile()` (wanted devices vs. open devices; restart only on a mismatch). It runs on startup, on `WM_DEVICECHANGE` (debounced 500 ms), on an unrequested `stopped` notification, when the window opens, and on the meter tick while visible.
- **Device loss:** when an unplugged explicit device fails to stop, miniaudio sends no notification. That case is caught by `WM_DEVICECHANGE`, or by the meter-tick check while visible. Not caught: an endpoint disabled in Sound settings while voz sits in the tray, and a default-mic change with no hardware event. Both are picked up the next time the window opens. Closing that gap would mean our own `IMMNotificationClient` (COM), not polling.
- **Never the default output:** with no saved output and no "CABLE Input", voz doesn't start. Falling back to speakers would make a mic → speakers feedback loop.
- **Allocation:** miniaudio mallocs inside `device_init`, so a device restart allocates. That's outside our code and happens only on device change, never in the callback.

---

## 14. Split: Odin core + native settings app

The core stays small and always running; the settings UI is a separate process that exists only while its window is open. On Windows that's `voz-settings.exe` (WinUI 3, C#, NativeAOT, self-contained, `settings/`). The Odin-drawn UI stays as the Linux settings frontend. Shipping is one unpackaged folder: `voz.exe` plus `voz-settings/`.

| Process | Owns | Memory |
|---|---|---|
| `voz.exe` (Odin) | audio, DSP, config file, tray icon, device reconcile | a few MB, always |
| `voz-settings.exe` (C#) | the settings window only | ~100 MB, only while open |

**The link:** one named shared-memory block, `Local\voz.link` (Linux later: `shm_open`/`memfd`). The core creates it at startup and keeps `g_meters` and `g_exchange` inside it, so the audio thread's code is unchanged. It's one page, pagefile-backed.

```odin
Link :: struct {
	magic, version:    u32,  // LINK_MAGIC, LINK_VERSION: a frontend refuses anything else
	size:              u32,  // size_of(Link)
	meters_offset:     u32,  // offsets and sizes let a foreign frontend check its mirror
	meters_size:       u32,
	exchange_offset:   u32,
	params_size:       u32,
	core_pid:          u32,  // liveness: the frontend watches this process
	meters:            Meters,
	exchange:          Param_Exchange,
}
```

**Rules:**
- The audio thread doesn't know the link exists: it still sees `^Meters` and `^Param_Exchange`.
- One frontend at a time is the exchange's writer (it's single-writer). On Windows that becomes the settings app once it controls params (phase 2).
- Meter peaks are read-and-reset, so only the visible frontend reads them.
- Mirrors in C# are checked against the header's sizes and offsets at connect; a mismatch means "voz and voz-settings are different versions".
- The core never waits on the frontend. If the settings app crashes, the core doesn't notice or care.

**Phases:**
1. **Meters (done first):** the link exists; the settings app shows live meters, and says when voz isn't running.
2. **Params:** C# mirror of `dsp.Params`; the settings app publishes into the exchange and posts `WM_APP_PARAMS` to the core's window, which saves the config (debounced, as now). A `params` copy in the link gives the settings app the current values when it opens.
3. **Devices:** the core writes the device list into the link; the settings app posts the selection.
4. **Tray launches the app:** on Windows the core keeps a hidden message window and the tray; clicking it launches or focuses `voz-settings.exe`. The Odin window code becomes Linux-only.
