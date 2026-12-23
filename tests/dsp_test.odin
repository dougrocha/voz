package tests

// Offline tests: `odin test tests`. Platform independent (dsp + shared only).

import "core:math"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "../config"
import "../dsp"
import "../shared"

FS :: f32(dsp.SAMPLE_RATE)

// Deterministic white noise in [-1, 1].
Lcg :: struct { s: u32 }
lcg_next :: proc(r: ^Lcg) -> f32 {
	r.s = r.s * 1664525 + 1013904223
	return f32(r.s >> 8) / f32(1 << 23) - 1
}

Signal :: enum { Sine, Noise, Silence }

// Runs `seconds` of signal through the chain in blocks whose sizes cycle through `sizes`.
// Returns false (and reports) on the first NaN/Inf or out-of-range sample.
run :: proc(t: ^testing.T, ch: ^dsp.Chain, sig: Signal, amp: f32, seconds: f32, sizes: []int) -> bool {
	buf: [dsp.MAX_BLOCK]f32
	rng := Lcg{1}
	phase: f32
	inc := 2 * math.PI * 1000 / FS
	total := int(seconds * FS)
	done, si := 0, 0
	for done < total {
		n := min(sizes[si % len(sizes)], total - done)
		si += 1
		block := buf[:n]
		for &s in block {
			switch sig {
			case .Sine:    s = amp * math.sin(phase); phase += inc; if phase > 2 * math.PI do phase -= 2 * math.PI
			case .Noise:   s = amp * lcg_next(&rng)
			case .Silence: s = 0
			}
		}
		dsp.chain_process(ch, block)
		for s, i in block {
			if math.is_nan(s) || math.is_inf(s) || abs(s) > 1 {
				testing.expectf(t, false, "bad sample %v at %d (+%d)", s, done, i)
				return false
			}
		}
		done += n
	}
	return true
}

SIZES := []int{1, 31, 32, 33, 480, dsp.MAX_BLOCK, 7, 256}

// Finite coefficients with the poles inside the unit circle, and finite state. The output can't
// show it: it is clamped, and a chain that goes bad starts over.
filter_sound :: proc(f: dsp.Biquad) -> bool {
	for v in ([]f32{f.b0, f.b1, f.b2, f.a1, f.a2, f.z1, f.z2}) do if !(abs(v) <= max(f32)) do return false
	return abs(f.a2) < 1 && abs(f.a1) < 1 + f.a2
}

@(test)
chain_every_eq_kind_and_extremes :: proc(t: ^testing.T) {
	p := dsp.params_default()
	p.eq = {
		{.Peaking,    100,   0.3,  12},
		{.Low_Shelf,  200,   1.0, -12},
		{.High_Shelf, 10000, 0.5,  12},
		{.Peaking,    20000, 8.0, -12},
	}
	p.highpass_hz = 20
	p.comp_ratio = 1 // no-op compressor path
	p.gate_attack_ms, p.gate_release_ms, p.gate_hold_ms = 0, 0, 0
	p.comp_attack_ms, p.comp_release_ms = 0, 0
	ch: dsp.Chain
	dsp.chain_init(&ch, &p, FS)
	testing.expect(t, run(t, &ch, .Noise, 1, 1, SIZES))
	testing.expect(t, ch.eq_count == 4)

	// Every kind at every limit the config lets through.
	c := config.config_default()
	for kind in dsp.EQ_Kind do for hz in ([]f32{0, 1e9}) do for q in ([]f32{0, 1e9}) do for gain in ([]f32{-1e9, 1e9}) {
		for &b in c.params.eq do b = {kind, hz, q, gain}
		config.config_sanitize(&c)
		dsp.chain_init(&ch, &c.params, FS)
		if !run(t, &ch, .Noise, 1, 0.1, SIZES) do return
		sound := filter_sound(ch.highpass)
		for i in 0 ..< ch.eq_count do sound &= filter_sound(ch.eq[ch.eq_active[i]])
		if !testing.expectf(t, sound, "bad filter for %v", c.params.eq[0]) do return
	}
}

@(test)
chain_gate_closes_on_quiet_input :: proc(t: ^testing.T) {
	p := dsp.params_default()
	p.highpass_on, p.comp_on = false, false
	for &b in p.eq do b.kind = .Off
	ch: dsp.Chain
	dsp.chain_init(&ch, &p, FS)
	run(t, &ch, .Noise, 0.001, 1, SIZES) // -60 dBFS, below the -45 dB threshold
	testing.expectf(t, ch.gate.gain < 0.01, "gate gain %v", ch.gate.gain)
	run(t, &ch, .Sine, 0.5, 0.2, SIZES)
	testing.expectf(t, ch.gate.gain > 0.99, "gate gain %v", ch.gate.gain)
}

@(test)
chain_compressor_reduces_gain :: proc(t: ^testing.T) {
	p := dsp.params_default()
	p.highpass_on, p.gate_on = false, false
	for &b in p.eq do b.kind = .Off
	p.comp_thresh_db, p.comp_ratio, p.comp_makeup_db = -20, 4, 0
	ch: dsp.Chain
	dsp.chain_init(&ch, &p, FS)
	run(t, &ch, .Sine, 1, 0.5, SIZES) // 0 dBFS peak: 20 dB over, expect ~15 dB GR
	testing.expectf(t, abs(ch.comp.gr_db - 15) < 1, "gr %v dB", ch.comp.gr_db)
}

@(test)
exchange_latest_wins :: proc(t: ^testing.T) {
	x: shared.Param_Exchange
	p := dsp.params_default()
	shared.exchange_init(&x, p)

	_, changed := shared.exchange_acquire(&x)
	testing.expect(t, !changed)

	p.input_gain_db = 1; shared.exchange_publish(&x, p)
	p.input_gain_db = 2; shared.exchange_publish(&x, p)
	got, c2 := shared.exchange_acquire(&x)
	testing.expect(t, c2 && got.input_gain_db == 2)
	_, c3 := shared.exchange_acquire(&x)
	testing.expect(t, !c3)

	// Both sides at once: the reader never sees a half-written or an older value.
	Both :: struct { x: shared.Param_Exchange, stop: bool }
	stamped :: proc(n: f32) -> dsp.Params {
		p := dsp.params_default()
		p.input_gain_db, p.output_gain_db, p.limiter_ceiling_db = n, n, n
		for &b in p.eq do b.gain_db = n
		return p
	}
	both := new(Both)
	defer free(both)
	shared.exchange_init(&both.x, stamped(0))
	writer := thread.create_and_start_with_poly_data(both, proc(both: ^Both) {
		for n := 1; n < 1 << 24 && !sync.atomic_load(&both.stop); n += 1 do shared.exchange_publish(&both.x, stamped(f32(n)))
	})
	defer {
		sync.atomic_store(&both.stop, true)
		thread.destroy(writer) // joins
	}
	last: f32
	start := time.tick_now()
	for time.tick_since(start) < 200 * time.Millisecond {
		got, _ := shared.exchange_acquire(&both.x)
		n := got.input_gain_db
		whole := true
		for _ in 0 ..< 8 do whole &= got.input_gain_db == n && got.eq[3].gain_db == n && got.output_gain_db == n && got.limiter_ceiling_db == n
		if !testing.expectf(t, whole && n >= last, "read %v after %v, half written: %v", n, last, !whole) do return
		last = n
	}
	testing.expect(t, last > 0, "the writer ran")
}

@(test)
meters_peak_hold_and_reset :: proc(t: ^testing.T) {
	m: shared.Meters
	shared.meters_store(&m, {in_peak = 0.5, out_peak = 0.25, comp_gr_db = 3, limiter_gr_db = 6})
	shared.meters_store(&m, {in_peak = 0.1, out_peak = 0.75, comp_gr_db = 1, limiter_gr_db = 2})
	s := shared.meters_load(&m)
	testing.expect(t, s.in_peak == 0.5 && s.out_peak == 0.75)
	testing.expect(t, s.comp_gr_db == 1)
	testing.expect(t, s.limiter_gr_db == 6, "held like the levels")
	s = shared.meters_load(&m)
	testing.expect(t, s.in_peak == 0 && s.out_peak == 0 && s.limiter_gr_db == 0)
}

// Noise suppression (RNNoise)

// Only the NS stage: everything else off.
ns_only :: proc() -> dsp.Params {
	p := dsp.params_default()
	p.highpass_on, p.gate_on, p.comp_on = false, false, false
	for &b in p.eq do b.kind = .Off
	p.ns_on = true
	return p
}

@(test)
ns_dry_path_is_delay_aligned :: proc(t: ^testing.T) {
	st := dsp.rnnoise_create(nil)
	defer dsp.rnnoise_destroy(st)
	p := ns_only()
	p.ns_strength = 0 // pure (delayed) dry: must be the input shifted by exactly NS_DELAY
	ch: dsp.Chain
	dsp.chain_init(&ch, &p, FS, st)

	N :: dsp.RNNOISE_FRAME * 20
	input, output: [N]f32
	rng := Lcg{11}
	for &s in input do s = 0.5 * lcg_next(&rng)
	output = input
	for i := 0; i < N; i += dsp.RNNOISE_FRAME do dsp.chain_process(&ch, output[i:][:dsp.RNNOISE_FRAME])
	ok := true
	for i in dsp.NS_DELAY ..< N do if output[i] != input[i - dsp.NS_DELAY] { ok = false; break }
	testing.expect(t, ok, "dry path must equal input delayed by NS_DELAY")
}

@(test)
ns_suppresses_steady_noise :: proc(t: ^testing.T) {
	st := dsp.rnnoise_create(nil)
	defer dsp.rnnoise_destroy(st)
	p := ns_only()
	ch: dsp.Chain
	dsp.chain_init(&ch, &p, FS, st)
	rng := Lcg{5}
	buf: [dsp.RNNOISE_FRAME]f32
	e_in, e_out: f64
	for f in 0 ..< 200 {
		for &s in buf do s = 0.1 * lcg_next(&rng)
		if f >= 50 do for s in buf do e_in += f64(s * s)
		dsp.chain_process(&ch, buf[:])
		if f >= 50 do for s in buf do e_out += f64(s * s)
	}
	db := 10 * math.log10(e_in / max(e_out, 1e-12))
	testing.expectf(t, db > 20, "only %.1f dB of noise reduction", db)
	testing.expect(t, ch.vad < 0.2, "noise isn't voice")
}

@(test)
voice_gate_rejects_loud_noise :: proc(t: ^testing.T) {
	st := dsp.rnnoise_create(nil)
	defer dsp.rnnoise_destroy(st)
	p := ns_only()
	p.ns_strength = 0                 // keep the noise in the signal: only the gate decides
	p.gate_on, p.gate_voice = true, true
	p.gate_thresh_db = -45            // the noise (~-20 dBFS) is far above the level threshold
	ch: dsp.Chain
	dsp.chain_init(&ch, &p, FS, st)
	rng := Lcg{9}
	buf: [dsp.RNNOISE_FRAME]f32
	for _ in 0 ..< 100 {
		for &s in buf do s = 0.1 * lcg_next(&rng)
		dsp.chain_process(&ch, buf[:])
	}
	testing.expectf(t, ch.gate.gain < 0.01, "voice gate stayed open on noise (gain %v)", ch.gate.gain)

	// Same noise, level-only gate: stays open. That's the difference the voice gate makes.
	p.gate_voice = false
	dsp.chain_apply_params(&ch, &p, FS)
	for _ in 0 ..< 50 {
		for &s in buf do s = 0.1 * lcg_next(&rng)
		dsp.chain_process(&ch, buf[:])
	}
	testing.expectf(t, ch.gate.gain > 0.99, "level gate should be open (gain %v)", ch.gate.gain)
}

@(test)
ns_overload_suspends_until_reenabled :: proc(t: ^testing.T) {
	st := dsp.rnnoise_create(nil)
	defer dsp.rnnoise_destroy(st)
	p := ns_only()
	ch: dsp.Chain
	dsp.chain_init(&ch, &p, FS, st)
	testing.expect(t, ch.ns_run)

	dsp.chain_suspend_ns(&ch)
	p.input_gain_db = 3 // an unrelated edit must not resume it
	dsp.chain_apply_params(&ch, &p, FS)
	testing.expect(t, !ch.ns_run && dsp.chain_stats(&ch).ns_suspended)

	p.ns_on = false; dsp.chain_apply_params(&ch, &p, FS)
	p.ns_on = true;  dsp.chain_apply_params(&ch, &p, FS)
	testing.expect(t, ch.ns_run && !ch.ns_suspended, "toggling it back on resumes")
}

// One bad sample from the mic driver must not leave the chain broken until the devices reopen.
@(test)
chain_recovers_from_a_bad_sample :: proc(t: ^testing.T) {
	st_a, st_b := dsp.rnnoise_create(nil), dsp.rnnoise_create(nil)
	defer { dsp.rnnoise_destroy(st_a); dsp.rnnoise_destroy(st_b) }
	Case :: struct { bad: f32, ns, highpass: bool }
	for c in ([]Case{{math.nan_f32(), false, true}, {math.nan_f32(), false, false}, {math.inf_f32(1), false, true}, {math.nan_f32(), true, true}}) {
		p := dsp.params_default()
		p.ns_on, p.highpass_on, p.ns_strength = c.ns, c.highpass, 0.5
		ch, clean: dsp.Chain
		dsp.chain_init(&ch, &p, FS, c.ns ? st_a : nil)
		dsp.chain_init(&clean, &p, FS, c.ns ? st_b : nil)
		buf, ref: [480]f32
		for block in 0 ..< 200 {
			for &s, i in buf do s = 0.5 * math.sin(2 * math.PI * 300 * f32(block * 480 + i) / FS)
			ref = buf
			if block == 50 do buf[7] = c.bad
			dsp.chain_process(&ch, buf[:])
			dsp.chain_process(&clean, ref[:])
			for s in buf do if !testing.expectf(t, abs(s) < 1, "%v: block %d holds %v", c, block, s) do return
		}
		// Long since over it: the same sound as a chain that never saw it.
		peak, want: f32
		for s in buf do peak = max(peak, abs(s))
		for s in ref do want = max(want, abs(s))
		testing.expectf(t, want > 0.01 && abs(peak - want) < 0.05 * want, "%v: peak %v, want %v", c, peak, want)
	}
}

// The EQ page draws biquad_db, so it has to match the filter design.
@(test)
biquad_response_matches_design :: proc(t: ^testing.T) {
	FS :: f32(48_000)
	peak := dsp.coefs_peaking(FS, 1000, 1, 6)
	testing.expectf(t, abs(dsp.biquad_db(peak, FS, 1000) - 6) < 0.01, "peak gain at f0: %v", dsp.biquad_db(peak, FS, 1000))
	testing.expect(t, abs(dsp.biquad_db(peak, FS, 20)) < 0.1, "peaking is flat far below f0")

	shelf := dsp.coefs_shelf(FS, 8000, 1, 4, true)
	testing.expect(t, abs(dsp.biquad_db(shelf, FS, 20_000) - 4) < 0.3, "high shelf reaches its gain")
	testing.expect(t, abs(dsp.biquad_db(shelf, FS, 100)) < 0.05, "and is flat at the low end")

	hp := dsp.coefs_highpass(FS, 80, 0.7071)
	testing.expect(t, abs(dsp.biquad_db(hp, FS, 80) + 3.01) < 0.05, "Butterworth high-pass is -3 dB at cutoff")

	_, on := dsp.band_coefs(FS, {kind = .Off})
	testing.expect(t, !on)
}

@(test)
chain_output_stays_under_limiter_ceiling :: proc(t: ^testing.T) {
	p := dsp.params_default()
	p.input_gain_db = 24
	p.comp_makeup_db = 24
	p.limiter_ceiling_db = -3
	ch: dsp.Chain
	dsp.chain_init(&ch, &p, FS)
	block: [480]f32
	ceil := dsp.db_to_lin(-3)
	for b in 0 ..< 100 {
		for &s, i in block do s = 0.8 * math.sin(f32(b * 480 + i) * 2 * math.PI * 300 / FS)
		dsp.chain_process(&ch, block[:])
		for s in block do testing.expectf(t, abs(s) <= ceil + 1e-6, "block %d: %v over %v", b, abs(s), ceil)
		if abs(block[0]) > ceil + 1e-6 do return
	}
}
