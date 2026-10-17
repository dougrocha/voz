# voz — design plan

A tiny Windows mic processor: mic → DSP chain → VB-Cable. Odin, `vendor:miniaudio`, raw Win32.
No implementation here — types, signatures, data flow, and the performance rules every body must obey.

---

## 1. Goals and budgets

| Budget | Target | How |
|---|---|---|
| Idle CPU (window hidden) | ~0% outside the audio callback | No timers, no polling; UI thread blocks in `GetMessageW` |
| Audio CPU | < 0.5% of one core @ 48 kHz mono | Block processing, coefficients only on change, no transcendentals per sample |
| Heap after init | **0 allocations** | All state in fixed-size globals; `context.allocator` set to a panic allocator after `init` in debug builds |
| Working set | a few MB (mostly OS + miniaudio) | No GUI framework, no runtime asset loading |
| Latency | ~10–20 ms round trip | 48 kHz, small fixed period, shared-mode WASAPI |
| Binary | a few hundred KB | `-o:speed`, no extra libraries |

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

## 8. ui — native Win32, tray-first

```odin
package ui

import win "core:sys/windows"

Control_ID :: enum u16 {
	Bypass, Input_Gain,
	Highpass_On, Highpass_Hz,
	Gate_On, Gate_Thresh, Gate_Release,
	EQ_Band0_Gain, EQ_Band1_Gain, EQ_Band2_Gain, EQ_Band3_Gain,
	Comp_On, Comp_Thresh, Comp_Ratio, Comp_Makeup,
	Output_Gain,
	Capture_Device, Playback_Device,
	Meter_In, Meter_Out, Meter_GR,
}

App :: struct {
	hinst:     win.HINSTANCE,
	hwnd:      win.HWND,                          // settings window (hidden by default)
	controls:  [Control_ID]win.HWND,
	tray:      win.NOTIFYICONDATAW,
	visible:   bool,

	cfg:       config.Config,                     // UI-owned copy of params
	devices:   audio.Device_List,
	engine:    ^audio.Engine,
	exchange:  ^shared.Param_Exchange,
	meters:    ^shared.Meters,
	save_pending: bool,
}

ui_init     :: proc(app: ^App) -> bool            // register class, create window + controls, tray icon
ui_run      :: proc(app: ^App) -> int             // GetMessageW loop; returns exit code
ui_shutdown :: proc(app: ^App)

@(private) wnd_proc        :: proc "system" (hwnd: win.HWND, msg: u32, wp: win.WPARAM, lp: win.LPARAM) -> win.LRESULT
@(private) create_controls :: proc(app: ^App)
@(private) controls_from_params :: proc(app: ^App)                 // Params → slider positions
@(private) params_from_control  :: proc(app: ^App, id: Control_ID) // one control changed → Params, publish
@(private) show_window     :: proc(app: ^App, show: bool)          // starts/stops meter timer
@(private) tray_menu       :: proc(app: ^App)                      // Show, Bypass, Quit
@(private) on_device_lost  :: proc(app: ^App)                      // re-enumerate, try restart
```

**Messages and timers**
- `WM_HSCROLL` (trackbars), `WM_COMMAND` (checkboxes, combos) → `params_from_control` → `exchange_publish` → arm save timer.
- `WM_TIMER` meter timer at ~30 Hz, **only while visible**; killed on hide → zero wakeups in tray.
- `WM_TIMER` save timer, one-shot 1 s debounce.
- `WM_APP_DEVICE_LOST` posted from the miniaudio notification callback.
- `WM_APP_TRAY` → left-click toggles window, right-click opens `tray_menu`.

Native look: Common Controls v6 manifest in `resources.rc`, `InitCommonControlsEx`, `DEFAULT_GUI_FONT` / system message font. No custom drawing except optional meter bars (plain `FillRect`).

---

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
| Denormals | Set FTZ/DAZ in MXCSR at the start of the callback, or add a tiny DC offset; denormals are a classic CPU spike in silent tails |

Rough cost after the pass: about 30 multiply-adds per sample × 48k ≈ 1.5 M flops/s. That's negligible.

---

## 11. Build

```
odin build . -out:voz.exe -o:speed -subsystem:windows -resource:ui/resources.rc
```

## 12. Decisions

- **Output:** mono. VB-Cable presents it to apps.
- **Output route:** VB-Cable, permanently. voz should stay easy to download and share. A driver of our own would need Microsoft attestation signing (an EV certificate plus Partner Center) to load on other people's machines. If one gets written, it's a separate learning project (PortCls/WaveRT from the SysVAD sample, test-signed), not part of voz. `audio/` stays isolated regardless.
- **RNNoise:** deferred. The chain keeps room for one more stage.
- **Hotkeys:** plumbing only in v1 (`Hotkey_Action` enum, `WM_HOTKEY` dispatch, config fields). Nothing is registered by default.

## 13. Known caveats

- **Clock drift:** the mic and VB-Cable run on separate clocks. miniaudio's WASAPI duplex bridges them with a ring buffer and doesn't compensate, so expect an occasional glitch over long sessions. miniaudio doesn't report these to the callback, so `Meters.xruns` stays at 0 for now. Revisit only if it's audible. Real compensation would need separate capture and playback devices plus adaptive resampling, which means a third thread.
- **Sample rate:** "no conversion" holds only if Windows has both endpoints at 48 kHz. Otherwise miniaudio resamples in the callback (cheap linear SRC).
- **Device changes:** miniaudio's WASAPI auto-rerouting is **off**. Rerouting stops and restarts the device from a COM thread, which races our own stop/uninit. "Default mic" is resolved to an explicit device instead, and the UI runs `reconcile()` (wanted devices vs. open devices; restart only on a mismatch). It runs on startup, on `WM_DEVICECHANGE` (debounced 500 ms), on an unrequested `stopped` notification, when the window opens, and on the meter tick while visible.
- **Device loss:** when an unplugged explicit device fails to stop, miniaudio sends no notification. That case is caught by `WM_DEVICECHANGE`, or by the meter-tick check while visible. Not caught: an endpoint disabled in Sound settings while voz sits in the tray, and a default-mic change with no hardware event. Both are picked up the next time the window opens. Closing that gap would mean our own `IMMNotificationClient` (COM), not polling.
- **Never the default output:** with no saved output and no "CABLE Input", voz doesn't start. Falling back to speakers would make a mic → speakers feedback loop.
- **Allocation:** miniaudio mallocs inside `device_init`, so a device restart allocates. That's outside our code and happens only on device change, never in the callback.
