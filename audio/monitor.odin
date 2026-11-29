package audio

import "base:intrinsics"
import ma "vendor:miniaudio"

import "../dsp"
import "../shared"

// Monitor: a second, playback-only device that plays what voz sends to VB-Cable, so the user
// can hear themselves. The duplex callback feeds e.mon.ring; this device drains it on its own
// clock. Its failures never touch the main device.

Monitor :: struct {
	device:   ma.device,
	has_dev:  bool,         // UI thread only
	state:    Engine_State, // atomic, as Engine.state
	ring:     shared.Audio_Ring,
	gain:     u32,          // atomic f32 bits: linear gain wanted, set by the UI
	cur_gain: f32,          // monitor thread only: ramps toward gain each callback
}

monitor_state :: proc "contextless" (e: ^Engine) -> Engine_State {
	return intrinsics.atomic_load_explicit(&e.mon.state, .Acquire)
}

// UI thread. Like engine_running, for the monitor device.
monitor_running :: proc(e: ^Engine) -> bool {
	m := &e.mon
	return m.has_dev && monitor_state(e) == .Running && ma.device_get_state(&m.device) == .started
}

// Any thread. Takes effect within one monitor callback, ramped.
monitor_set_volume :: proc "contextless" (e: ^Engine, db: f32) {
	g := dsp.db_to_lin(clamp(db, dsp.MONITOR_DB_MIN, dsp.MONITOR_DB_MAX))
	intrinsics.atomic_store_explicit(&e.mon.gain, transmute(u32)g, .Relaxed)
}

// UI thread. nil id = system default output.
monitor_start :: proc(e: ^Engine, playback: ^ma.device_id) -> bool {
	monitor_stop(e)
	m := &e.mon

	cfg := ma.device_config_init(.playback)
	cfg.sampleRate                = dsp.SAMPLE_RATE
	cfg.periodSizeInFrames        = DEFAULT_PERIOD_FRAMES
	cfg.performanceProfile        = .low_latency
	cfg.noPreSilencedOutputBuffer = true
	cfg.noClip                    = true // post-limiter; the gain is at most +6 dB
	cfg.dataCallback              = monitor_callback
	cfg.notificationCallback      = monitor_notification
	cfg.pUserData                 = e
	cfg.playback.pDeviceID        = playback
	cfg.playback.format           = .f32
	cfg.playback.channels         = 1 // miniaudio copies mono to every device channel
	cfg.playback.shareMode        = .shared
	cfg.wasapi.usage              = .pro_audio
	cfg.wasapi.noAutoStreamRouting = true // as the main device: the UI resolves "default"

	if ma.device_init(&e.ctx, &cfg, &m.device) != .SUCCESS do return false
	m.has_dev = true

	// Keep about two periods of the slower side queued: enough to ride out jitter between
	// the two device clocks without adding much delay.
	period := max(e.period_frames, m.device.playback.internalPeriodSizeInFrames, DEFAULT_PERIOD_FRAMES)
	shared.ring_open(&m.ring, 2 * period)
	m.cur_gain = transmute(f32)intrinsics.atomic_load_explicit(&m.gain, .Relaxed)

	intrinsics.atomic_store_explicit(&m.state, Engine_State.Running, .Release)
	if ma.device_start(&m.device) != .SUCCESS {
		monitor_stop(e)
		return false
	}
	return true
}

monitor_stop :: proc(e: ^Engine) {
	m := &e.mon
	intrinsics.atomic_store_explicit(&m.state, Engine_State.Stopped, .Release)
	shared.ring_close(&m.ring)
	if m.has_dev do ma.device_uninit(&m.device)
	m.has_dev = false
}

@(private)
monitor_callback :: proc "c" (dev: ^ma.device, output, input: rawptr, frames: u32) {
	m := &(^Engine)(dev.pUserData).mon
	out := ([^]f32)(output)[:frames]
	shared.ring_read(&m.ring, out)

	want := transmute(f32)intrinsics.atomic_load_explicit(&m.gain, .Relaxed)
	g := m.cur_gain
	step := (want - g) / f32(max(frames, 1))
	for &s in out {
		g += step
		s *= g
	}
	m.cur_gain = want
}

@(private)
monitor_notification :: proc "c" (n: ^ma.device_notification) {
	if n.type != .stopped do return
	e := (^Engine)(n.pDevice.pUserData)
	_, lost := intrinsics.atomic_compare_exchange_strong_explicit(
		&e.mon.state, Engine_State.Running, Engine_State.Device_Lost, .Acq_Rel, .Acquire)
	if lost && e.ui_notify != nil do e.ui_notify()
}
