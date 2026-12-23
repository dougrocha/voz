package dsp

import "core:math"
import x86 "core:simd/x86"

// Mono f32 block processing. No allocations. Each stage runs as its own tight loop over the
// block so coefficients stay in registers. Transcendentals (pow/log/exp) only run when params
// change or once per COMP_SUBBLOCK samples, never per sample.

SAMPLE_RATE   :: 48_000
MAX_BLOCK     :: 1024
EQ_BANDS      :: 4
COMP_SUBBLOCK :: 32
DENORMAL_EPS  :: f32(1e-15)

db_to_lin :: #force_inline proc "contextless" (db: f32) -> f32 { return math.pow(f32(10), db / 20) }
lin_to_db :: #force_inline proc "contextless" (x: f32) -> f32  { return 20 * math.log10(max(x, f32(1e-9))) }

// Flush-to-zero + denormals-are-zero for the calling thread (MXCSR). Our stages flush their own
// state per block, but RNNoise's C code doesn't: its filters and GRU decay into denormals after
// speech stops, roughly doubling its cost. Call at the top of every audio callback.
@(enable_target_feature = "sse")
flush_denormals :: proc "contextless" () {
	when ODIN_ARCH == .amd64 {
		MXCSR_FTZ :: 0x8000
		MXCSR_DAZ :: 0x0040
		x86._mm_setcsr(x86._mm_getcsr() | MXCSR_FTZ | MXCSR_DAZ)
	}
}

// One-pole smoothing coefficient for a time constant in ms at sample rate fs.
time_coef :: proc "contextless" (ms, fs: f32) -> f32 {
	if ms <= 0 do return 0
	return math.exp(-1 / (ms * 0.001 * fs))
}

// Biquad (RBJ cookbook), transposed direct form II

Biquad_Coefs :: struct {
	b0, b1, b2, a1, a2: f32,
}

Biquad :: struct {
	using coefs: Biquad_Coefs,
	z1, z2:      f32,
}

@(private)
normalize :: proc "contextless" (b0, b1, b2, a0, a1, a2: f32) -> Biquad_Coefs {
	inv := 1 / a0
	return {b0 * inv, b1 * inv, b2 * inv, a1 * inv, a2 * inv}
}

coefs_highpass :: proc "contextless" (fs, f0, q: f32) -> Biquad_Coefs {
	w0    := 2 * math.PI * f0 / fs
	cw    := math.cos(w0)
	alpha := math.sin(w0) / (2 * q)
	return normalize((1 + cw) / 2, -(1 + cw), (1 + cw) / 2, 1 + alpha, -2 * cw, 1 - alpha)
}

coefs_peaking :: proc "contextless" (fs, f0, q, gain_db: f32) -> Biquad_Coefs {
	A     := math.pow(f32(10), gain_db / 40)
	w0    := 2 * math.PI * f0 / fs
	cw    := math.cos(w0)
	alpha := math.sin(w0) / (2 * q)
	return normalize(1 + alpha * A, -2 * cw, 1 - alpha * A, 1 + alpha / A, -2 * cw, 1 - alpha / A)
}

// slope: shelf steepness S (1 = steepest without overshoot). A high shelf is the low shelf
// mirrored: cos(w0) and the two odd coefficients change sign.
coefs_shelf :: proc "contextless" (fs, f0, slope, gain_db: f32, high: bool) -> Biquad_Coefs {
	sign: f32 = high ? -1 : 1
	A     := math.pow(f32(10), gain_db / 40)
	w0    := 2 * math.PI * f0 / fs
	cw    := sign * math.cos(w0)
	alpha := math.sin(w0) / 2 * math.sqrt((A + 1 / A) * (1 / slope - 1) + 2)
	sA    := 2 * math.sqrt(A) * alpha
	return normalize(
		A * ((A + 1) - (A - 1) * cw + sA),
		sign * 2 * A * ((A - 1) - (A + 1) * cw),
		A * ((A + 1) - (A - 1) * cw - sA),
		(A + 1) + (A - 1) * cw + sA,
		sign * -2 * ((A - 1) + (A + 1) * cw),
		(A + 1) + (A - 1) * cw - sA,
	)
}

// Coefficients for one EQ band; ok = false when the band is off.
band_coefs :: proc "contextless" (fs: f32, b: EQ_Band) -> (c: Biquad_Coefs, ok: bool) {
	switch b.kind {
	case .Off:
	case .Peaking:    return coefs_peaking(fs, b.freq_hz, b.q, b.gain_db), true
	case .Low_Shelf:  return coefs_shelf(fs, b.freq_hz, b.q, b.gain_db, false), true
	case .High_Shelf: return coefs_shelf(fs, b.freq_hz, b.q, b.gain_db, true), true
	}
	return {}, false
}

// Magnitude response in dB at frequency f, from the coefficients. f64 because at low f the terms
// nearly cancel (cos w ≈ 1) and f32 leaves only noise; this is for drawing, not the audio path.
biquad_db :: proc "contextless" (c: Biquad_Coefs, fs, f: f32) -> f32 {
	b0, b1, b2, a1, a2 := f64(c.b0), f64(c.b1), f64(c.b2), f64(c.a1), f64(c.a2)
	phi := math.sin(math.PI * f64(f) / f64(fs)); phi *= phi // sin²(w/2)
	num := (b0 + b1 + b2) * (b0 + b1 + b2) - 4 * (b0 * b1 + 4 * b0 * b2 + b1 * b2) * phi + 16 * b0 * b2 * phi * phi
	den := (1 + a1 + a2) * (1 + a1 + a2) - 4 * (a1 + 4 * a2 + a1 * a2) * phi + 16 * a2 * phi * phi
	return f32(10 * math.log10(max(num, 1e-20) / max(den, 1e-20)))
}

biquad_block :: proc "contextless" (f: ^Biquad, block: []f32) {
	b0, b1, b2, a1, a2 := f.b0, f.b1, f.b2, f.a1, f.a2
	z1, z2 := f.z1, f.z2
	for &s in block {
		x := s
		y := b0 * x + z1
		z1 = b1 * x - a1 * y + z2
		z2 = b2 * x - a2 * y
		s = y
	}
	// Flush denormals once per block instead of paying for them per sample.
	if abs(z1) < DENORMAL_EPS do z1 = 0
	if abs(z2) < DENORMAL_EPS do z2 = 0
	f.z1, f.z2 = z1, z2
}

// Noise gate: peak detector + hold + smoothed gain toward floor

Gate :: struct {
	threshold:  f32, // linear
	floor:      f32, // linear gain when closed
	att, rel:   f32, // smoothing coefs
	hold:       i32, // samples
	hold_left:  i32,
	gain:       f32,
	voice_mode: bool, // also require speech (RNNoise VAD), not just level
	voice_open: bool, // VAD verdict for the current frame (hysteresis applied)
}

gate_block :: proc "contextless" (g: ^Gate, block: []f32) {
	thr, floor, att, rel, hold := g.threshold, g.floor, g.att, g.rel, g.hold
	gain, hold_left := g.gain, g.hold_left
	// Voice mode with no speech: nothing can open the gate this block (raise thr past any sample).
	if g.voice_mode && !g.voice_open do thr = max(f32)

	// Settled open: one more step toward 1 leaves the gain where it is, and the hold never runs
	// out in this block, so every sample gets the same gain. Only the hold counter needs a pass.
	open_c := 1 > gain ? att : rel
	if 1 + open_c * (gain - 1) == gain {
		h := hold_left
		ran_out: i32
		for s in block {
			h = abs(s) > thr ? hold : h - 1
			ran_out |= h
		}
		if ran_out >= 0 {
			scale(block, gain)
			g.hold_left = h
			return
		}
	}
	// Settled closed, and nothing in the block opens it.
	closed_c := floor > gain ? att : rel
	if hold_left == 0 && floor + closed_c * (gain - floor) == gain && !any_above(block, thr) {
		scale(block, gain)
		return
	}

	for &s in block {
		target := floor
		if abs(s) > thr {
			hold_left = hold
			target = 1
		} else if hold_left > 0 {
			hold_left -= 1
			target = 1
		}
		c := target > gain ? att : rel
		gain = target + c * (gain - target)
		s *= gain
	}
	g.gain, g.hold_left = gain, hold_left
}

// Compressor: linear-domain peak envelope per sample; gain computed in dB once per
// COMP_SUBBLOCK samples and linearly interpolated across the sub-block.

Compressor :: struct {
	threshold_db: f32,
	slope:        f32, // 1 - 1/ratio
	makeup_db:    f32,
	att, rel:     f32,
	env:          f32, // linear peak envelope
	gain:         f32, // linear gain applied at end of last sub-block
	gr_db:        f32, // last computed gain reduction, for meters
	makeup_lin:   f32, // db_to_lin(makeup_db): the gain while nothing is over the threshold
	quiet_env:    f32, // an envelope under this is under the threshold for certain; -1 = never
}

// Margin between quiet_env and the threshold: far more than log10 and pow can be off by.
@(private) COMP_QUIET_MARGIN_DB :: 0.01

@(private)
compressor_set :: proc "contextless" (c: ^Compressor, thresh_db, ratio, makeup_db: f32) {
	c.threshold_db = thresh_db
	c.slope        = 1 - 1 / max(ratio, 1)
	c.makeup_db    = makeup_db
	c.makeup_lin   = db_to_lin(makeup_db)
	// lin_to_db floors at -180 dB, so a threshold near that can't use the shortcut.
	c.quiet_env    = thresh_db > -170 ? db_to_lin(thresh_db - COMP_QUIET_MARGIN_DB) : -1
}

compressor_block :: proc "contextless" (c: ^Compressor, block: []f32) {
	att, rel := c.att, c.rel
	env, gain := c.env, c.gain

	for start := 0; start < len(block); start += COMP_SUBBLOCK {
		sub := block[start:min(start + COMP_SUBBLOCK, len(block))]

		// Envelope over the sub-block.
		for s in sub {
			x := abs(s)
			k := x > env ? att : rel
			env = x + k * (env - x)
		}
		if env < DENORMAL_EPS do env = 0

		// Clearly under the threshold: no reduction, so the target is the makeup gain and the
		// log and pow below would only arrive at the same numbers.
		if env < c.quiet_env {
			c.gr_db = 0
			target := c.makeup_lin
			if gain == target {
				scale(sub, gain)
				continue
			}
			step := (target - gain) / f32(len(sub))
			for &s in sub {
				gain += step
				s *= gain
			}
			gain = target
			continue
		}

		// One log + one pow per sub-block.
		over   := lin_to_db(env) - c.threshold_db
		gr     := over > 0 ? over * c.slope : 0
		target := db_to_lin(c.makeup_db - gr)
		c.gr_db = gr

		// Ramp gain from previous to target across the sub-block (no zipper noise).
		step := (target - gain) / f32(len(sub))
		for &s in sub {
			gain += step
			s *= gain
		}
		gain = target
	}

	c.env, c.gain = env, gain
}

// Limiter: instant attack, smooth release, no lookahead (no added latency). Gain drops to exactly
// ceiling / |x| on a sample that would go over, so the output never exceeds the ceiling.

LIMITER_RELEASE_MS :: 60

Limiter :: struct {
	ceiling: f32, // linear
	rel:     f32,
	gain:    f32,
	gr_db:   f32, // deepest reduction in the last block, for meters
}

limiter_block :: proc "contextless" (l: ^Limiter, block: []f32) {
	ceil, rel, g := l.ceiling, l.rel, l.gain
	// Nothing over the ceiling and the gain has finished recovering: one gain for the block.
	if len(block) > 0 && !any_above(block, ceil) {
		idle: f32 = 1 < g ? 1 : 1 + rel * (g - 1)
		if idle == g {
			scale(block, g)
			l.gr_db = -lin_to_db(min(1, g))
			return
		}
	}
	low: f32 = 1
	for &s in block {
		x := abs(s)
		target: f32 = x > ceil ? ceil / x : 1
		g = target < g ? target : target + rel * (g - target)
		s *= g
		low = min(low, g)
	}
	l.gain = g
	l.gr_db = -lin_to_db(low)
}

// Noise suppression: RNNoise on whole 480-sample frames. Output lags input by NS_DELAY,
// so the dry path runs through the same delay and strength is a phase-aligned dry/wet mix.

NS_DELAY :: 2 * RNNOISE_FRAME // 20 ms: window overlap + one frame of lookahead (measured)

@(private)
ns_block :: proc "contextless" (ch: ^Chain, block: []f32) {
	// Fixed-size device callbacks deliver whole frames; anything else passes through.
	if len(block) % RNNOISE_FRAME != 0 do return
	mix := ch.ns_mix
	pos := ch.ns_pos
	for start := 0; start < len(block); start += RNNOISE_FRAME {
		frame := block[start:][:RNNOISE_FRAME]
		x, wet: [RNNOISE_FRAME]f32
		for v, i in frame do x[i] = v * 32768 // RNNoise works on int16-scaled floats
		vad := rnnoise_process_frame(ch.ns, &wet[0], &x[0])
		// pos only ever advances by whole frames, so the delay line never wraps inside one.
		delay := ch.ns_dry[pos:][:RNNOISE_FRAME]
		for &v, i in frame {
			dry := delay[i]
			delay[i] = v
			v = dry + (wet[i] * (1.0 / 32768) - dry) * mix
		}
		pos += RNNOISE_FRAME
		if pos == NS_DELAY do pos = 0
		ch.vad = vad
		// Hysteresis so a word doesn't flutter the gate: open at thr, close below half of it.
		g := &ch.gate
		g.voice_open = vad >= ch.voice_thresh || (g.voice_open && vad >= ch.voice_thresh * 0.5)
	}
	ch.ns_pos = pos
}

// Audio thread: the overload guard tripped. Stays off until the user re-enables it.
chain_suspend_ns :: proc "contextless" (ch: ^Chain) {
	ch.ns_suspended = true
	ch.ns_run = false
	ch.gate.voice_mode = false // no VAD: fall back to the level gate
}

// No stale audio from RNNoise's overlap buffers or the dry delay.
@(private)
ns_restart :: proc "contextless" (ch: ^Chain) {
	rnnoise_init(ch.ns, nil)
	ch.ns_dry = {}
	ch.ns_pos = 0
	ch.vad = 0
	ch.gate.voice_open = false
}

// Mute: a short ramp to silence and back, so push-to-talk doesn't click.
MUTE_RAMP_MS :: 5

// Returns false if the block went through untouched.
@(private)
mute_block :: proc "contextless" (ch: ^Chain, block: []f32) -> bool {
	target: f32 = ch.mute ? 0 : 1
	g := ch.mute_gain
	if g == target {
		if target == 1 do return false
		for &s in block do s = 0
		return true
	}
	step := ch.mute_step
	for &s in block {
		g = target > g ? min(g + step, target) : max(g - step, target)
		s *= g
	}
	ch.mute_gain = g
	return true
}

// Chain

Chain :: struct {
	bypass:      bool,
	mute:        bool,
	highpass_on: bool,
	gate_on:     bool,
	comp_on:     bool,
	limiter_on:  bool,

	input_gain:  f32, // linear, precomputed
	output_gain: f32, // linear, precomputed
	mute_gain:   f32, // ramps toward 0 (muted) or 1
	mute_step:   f32, // per sample

	highpass:    Biquad,
	gate:        Gate,
	eq:          [EQ_BANDS]Biquad,
	eq_active:   [EQ_BANDS]u8, // indices of enabled bands, packed
	eq_count:    int,
	comp:        Compressor,
	limiter:     Limiter,

	// Noise suppression. ns is owned by the engine (created once); nil = unavailable.
	ns:           ^Denoise_State,
	ns_on:        bool, // suppression wanted (Params)
	ns_run:       bool, // RNNoise runs: suppression or voice gate, and not suspended
	ns_suspended: bool, // overload guard tripped
	ns_mix:       f32,  // 0 = delayed dry only (VAD for the voice gate), 1 = fully suppressed
	ns_dry:       [NS_DELAY]f32,
	ns_pos:       int,
	vad:          f32,  // last frame's voice probability
	voice_thresh: f32,

	// Per-block detector values for meters.
	in_peak:     f32,
	out_peak:    f32,
}

Chain_Stats :: struct {
	in_peak, out_peak, comp_gr_db, limiter_gr_db: f32,
	vad:          f32,  // < 0 when RNNoise isn't running
	ns_suspended: bool,
}

chain_reset_state :: proc "contextless" (ch: ^Chain) {
	ch.highpass.z1, ch.highpass.z2 = 0, 0
	for &b in ch.eq do b.z1, b.z2 = 0, 0
	ch.gate.hold_left = 0
	ch.gate.gain      = ch.gate.floor
	ch.comp.env       = 0
	ch.comp.gain      = db_to_lin(ch.comp.makeup_db)
	ch.limiter.gain   = 1
	ch.mute_gain      = ch.mute ? 0 : 1
	ch.in_peak, ch.out_peak = 0, 0
	ch.comp.gr_db, ch.limiter.gr_db = 0, 0
}

@(private)
all_finite :: proc "contextless" (block: []f32) -> bool {
	for s in block do if !(abs(s) <= max(f32)) do return false
	return true
}

// In place, mono. len(block) <= MAX_BLOCK.
chain_process :: proc "contextless" (ch: ^Chain, block: []f32) {
	if ch.bypass {
		ch.in_peak  = block_peak(block)
		ch.out_peak = mute_block(ch, block) ? block_peak(block) : ch.in_peak
		return
	}

	ch.in_peak = gain_peak(block, ch.input_gain)

	if ch.highpass_on do biquad_block(&ch.highpass, block)
	if ch.ns_run      do ns_block(ch, block)
	if ch.gate_on     do gate_block(&ch.gate, block)
	eq_block(ch, block)
	if ch.comp_on     do compressor_block(&ch.comp, block)

	scale(block, ch.output_gain)
	if ch.limiter_on do limiter_block(&ch.limiter, block)
	// A NaN or Inf stays in the filter and envelope state for good: drop the block and start over.
	// Checked before mute, which would hide it.
	if !all_finite(block) {
		for &s in block do s = 0
		chain_reset_state(ch)
		if ch.ns_run do ns_restart(ch)
	}
	mute_block(ch, block)
	ch.out_peak = clamp_peak(block)
}

chain_stats :: proc "contextless" (ch: ^Chain) -> Chain_Stats {
	return {
		in_peak    = ch.in_peak,
		out_peak   = ch.out_peak,
		comp_gr_db   = ch.comp_on ? ch.comp.gr_db : 0,
		limiter_gr_db = ch.limiter_on ? ch.limiter.gr_db : 0,
		vad          = ch.ns_run ? ch.vad : -1,
		ns_suspended = ch.ns_suspended,
	}
}
