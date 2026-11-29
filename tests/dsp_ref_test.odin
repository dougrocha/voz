package tests

import "base:intrinsics"
import "core:math"
import "core:testing"

import "../dsp"

// Pins the chain's output: a plain one-sample-at-a-time version of every stage, kept here as
// the reference, must give the same bits as dsp.chain_process for every block size.

ref_biquad :: proc(f: ^dsp.Biquad, block: []f32) {
	for &s in block {
		x := s
		y := f.b0 * x + f.z1
		f.z1 = f.b1 * x - f.a1 * y + f.z2
		f.z2 = f.b2 * x - f.a2 * y
		s = y
	}
	if abs(f.z1) < dsp.DENORMAL_EPS do f.z1 = 0
	if abs(f.z2) < dsp.DENORMAL_EPS do f.z2 = 0
}

ref_gate :: proc(g: ^dsp.Gate, block: []f32) {
	thr := g.threshold
	if g.voice_mode && !g.voice_open do thr = max(f32)
	for &s in block {
		target := g.floor
		if abs(s) > thr {
			g.hold_left = g.hold
			target = 1
		} else if g.hold_left > 0 {
			g.hold_left -= 1
			target = 1
		}
		c := target > g.gain ? g.att : g.rel
		g.gain = target + c * (g.gain - target)
		s *= g.gain
	}
}

ref_compressor :: proc(c: ^dsp.Compressor, block: []f32) {
	for start := 0; start < len(block); start += dsp.COMP_SUBBLOCK {
		sub := block[start:min(start + dsp.COMP_SUBBLOCK, len(block))]
		for s in sub {
			x := abs(s)
			k := x > c.env ? c.att : c.rel
			c.env = x + k * (c.env - x)
		}
		if c.env < dsp.DENORMAL_EPS do c.env = 0
		over   := dsp.lin_to_db(c.env) - c.threshold_db
		gr     := over > 0 ? over * c.slope : 0
		target := dsp.db_to_lin(c.makeup_db - gr)
		c.gr_db = gr
		step := (target - c.gain) / f32(len(sub))
		for &s in sub {
			c.gain += step
			s *= c.gain
		}
		c.gain = target
	}
}

ref_limiter :: proc(l: ^dsp.Limiter, block: []f32) {
	low: f32 = 1
	for &s in block {
		x := abs(s)
		target: f32 = x > l.ceiling ? l.ceiling / x : 1
		l.gain = target < l.gain ? target : target + l.rel * (l.gain - target)
		s *= l.gain
		low = min(low, l.gain)
	}
	l.gr_db = -dsp.lin_to_db(low)
}

ref_ns :: proc(ch: ^dsp.Chain, block: []f32) {
	if len(block) % dsp.RNNOISE_FRAME != 0 do return
	for start := 0; start < len(block); start += dsp.RNNOISE_FRAME {
		frame := block[start:][:dsp.RNNOISE_FRAME]
		x, wet: [dsp.RNNOISE_FRAME]f32
		for v, i in frame do x[i] = v * 32768
		vad := dsp.rnnoise_process_frame(ch.ns, &wet[0], &x[0])
		for &v, i in frame {
			dry := ch.ns_dry[ch.ns_pos]
			ch.ns_dry[ch.ns_pos] = v
			ch.ns_pos += 1
			if ch.ns_pos == dsp.NS_DELAY do ch.ns_pos = 0
			v = dry + (wet[i] * (1.0 / 32768) - dry) * ch.ns_mix
		}
		ch.vad = vad
		g := &ch.gate
		g.voice_open = vad >= ch.voice_thresh || (g.voice_open && vad >= ch.voice_thresh * 0.5)
	}
}

ref_mute :: proc(ch: ^dsp.Chain, block: []f32) -> bool {
	target: f32 = ch.mute ? 0 : 1
	if ch.mute_gain == target {
		if target == 1 do return false
		for &s in block do s = 0
		return true
	}
	for &s in block {
		g := ch.mute_gain
		ch.mute_gain = target > g ? min(g + ch.mute_step, target) : max(g - ch.mute_step, target)
		s *= ch.mute_gain
	}
	return true
}

ref_peak :: proc(block: []f32) -> f32 {
	p: f32
	for s in block do p = max(p, abs(s))
	return p
}

ref_chain :: proc(ch: ^dsp.Chain, block: []f32) {
	if ch.bypass {
		ch.in_peak  = ref_peak(block)
		ch.out_peak = ref_mute(ch, block) ? ref_peak(block) : ch.in_peak
		return
	}
	for &s in block do s *= ch.input_gain
	ch.in_peak = ref_peak(block)
	if ch.highpass_on do ref_biquad(&ch.highpass, block)
	if ch.ns_run      do ref_ns(ch, block)
	if ch.gate_on     do ref_gate(&ch.gate, block)
	for i in 0 ..< ch.eq_count do ref_biquad(&ch.eq[ch.eq_active[i]], block)
	if ch.comp_on     do ref_compressor(&ch.comp, block)
	for &s in block do s *= ch.output_gain
	if ch.limiter_on do ref_limiter(&ch.limiter, block)
	ref_mute(ch, block)
	for &s in block do s = clamp(s, -1, 1)
	ch.out_peak = ref_peak(block)
}

// Six seconds: speech-like bursts, a long near-silence (the gate closes and settles), a stretch
// loud enough to hit the limiter, then exact silence.
ref_signal :: proc(i: int, rng: ^Lcg) -> f32 {
	t := f32(i) / FS
	n := lcg_next(rng)
	switch {
	case t < 1.5:
		env := max(math.sin(2 * math.PI * 3.1 * t), 0)
		return env * (0.5 * math.sin(2 * math.PI * 180 * t) + 0.2 * math.sin(2 * math.PI * 2400 * t) + 0.1 * n)
	case t < 4.5:
		return 0.0005 * n
	case t < 5.5:
		return 1.6 * math.sin(2 * math.PI * 440 * t) + 0.3 * n
	}
	return 0
}

Ref_Case :: struct {
	name: string,
	ns:   bool,
	edit: proc(p: ^dsp.Params),
}

REF_CASES := []Ref_Case{
	{"defaults", false, proc(p: ^dsp.Params) { p.ns_on = false }},
	{"defaults with noise suppression", true, proc(p: ^dsp.Params) {}},
	{"voice gate", true, proc(p: ^dsp.Params) { p.gate_voice = true }},
	{"half-strength suppression", true, proc(p: ^dsp.Params) { p.ns_strength = 0.5 }},
	{"four bands", false, proc(p: ^dsp.Params) { p.ns_on = false; p.eq[3] = {.Low_Shelf, 120, 0.8, 3} }},
	{"one band", false, proc(p: ^dsp.Params) { p.ns_on = false; p.eq[0].kind = .Off; p.eq[1].kind = .Off }},
	{"two bands, gaps", false, proc(p: ^dsp.Params) { p.ns_on = false; p.eq[0].kind = .Off; p.eq[3] = {.Peaking, 500, 2, -6} }},
	{"no bands", false, proc(p: ^dsp.Params) { p.ns_on = false; for &b in p.eq do b.kind = .Off }},
	{"everything off", false, proc(p: ^dsp.Params) {
		p.ns_on, p.highpass_on, p.gate_on, p.comp_on, p.limiter_on = false, false, false, false, false
	}},
	{"hot input", false, proc(p: ^dsp.Params) { p.ns_on = false; p.input_gain_db = 18; p.comp_makeup_db = 12 }},
	{"ratio 1, quiet", false, proc(p: ^dsp.Params) { p.ns_on = false; p.comp_ratio = 1; p.input_gain_db = -20 }},
	{"low thresholds", false, proc(p: ^dsp.Params) { p.ns_on = false; p.comp_thresh_db = -60; p.gate_thresh_db = -60; p.limiter_ceiling_db = -12 }},
	{"no hold, slow gate", false, proc(p: ^dsp.Params) { p.ns_on = false; p.gate_hold_ms = 0; p.gate_attack_ms = 20; p.gate_release_ms = 400 }},
	{"instant times", false, proc(p: ^dsp.Params) { p.ns_on = false; p.gate_attack_ms = 0; p.gate_release_ms = 0; p.comp_attack_ms = 0 }},
}

ref_compare :: proc(t: ^testing.T, c: Ref_Case, sizes: []int, flush: bool) {
	p := dsp.params_default()
	c.edit(&p)
	st_a, st_b: ^dsp.Denoise_State
	if c.ns {
		st_a, st_b = dsp.rnnoise_create(nil), dsp.rnnoise_create(nil)
	}
	defer if c.ns { dsp.rnnoise_destroy(st_a); dsp.rnnoise_destroy(st_b) }
	a, b: dsp.Chain
	dsp.chain_init(&a, &p, FS, st_a)
	dsp.chain_init(&b, &p, FS, st_b)
	if flush do dsp.flush_denormals()

	rng := Lcg{11}
	buf_a, buf_b: [dsp.MAX_BLOCK]f32
	total := int(6 * FS)
	done, si := 0, 0
	for done < total {
		n := min(sizes[si % len(sizes)], total - done)
		si += 1
		// Params change mid-stream, as the UI would: mute and back, bypass and back, a new threshold.
		q := p
		switch si % 97 {
		case 20 ..< 30: q.mute = true
		case 40 ..< 45: q.bypass = true
		case 60 ..< 70: q.gate_thresh_db += 6; q.comp_thresh_db -= 6; q.limiter_ceiling_db -= 3
		}
		if si % 97 == 20 || si % 97 == 30 || si % 97 == 40 || si % 97 == 45 || si % 97 == 60 || si % 97 == 70 {
			dsp.chain_apply_params(&a, &q, FS)
			dsp.chain_apply_params(&b, &q, FS)
		}
		for i in 0 ..< n do buf_a[i] = ref_signal(done + i, &rng)
		copy(buf_b[:n], buf_a[:n])
		dsp.chain_process(&a, buf_a[:n])
		ref_chain(&b, buf_b[:n])
		for i in 0 ..< n {
			if transmute(u32)buf_a[i] != transmute(u32)buf_b[i] {
				testing.expectf(t, false, "%s: sample %d (block of %d, +%d): got %v, reference %v", c.name, done + i, n, i, buf_a[i], buf_b[i])
				return
			}
		}
		sa, sb := dsp.chain_stats(&a), dsp.chain_stats(&b)
		if sa != sb {
			testing.expectf(t, false, "%s: stats differ at %d: got %v, reference %v", c.name, done, sa, sb)
			return
		}
		done += n
	}
}

@(test)
chain_matches_reference :: proc(t: ^testing.T) {
	for c in REF_CASES {
		ref_compare(t, c, {480}, true)
		// RNNoise only runs on whole frames; the odd sizes exercise every other stage's block edges.
		ref_compare(t, c, {1, 2, 3, 4, 5, 31, 32, 33, 480, dsp.MAX_BLOCK, 7, 256, 960, 63}, true)
	}
}

// The test runner's threads don't flush denormals; the chain must still match without it.
@(test)
chain_matches_reference_denormals :: proc(t: ^testing.T) {
	for c in REF_CASES[:1] do ref_compare(t, c, {480, 64, 17}, false)
}

// RNNoise's pitch correlation is computed several lags at a time (vendor/rnnoise/src/pitch.c).
// Each lag must still be the plain running sum, one fused multiply-add per sample, in order.
// The last max_pitch % 4 lags go through a different RNNoise routine and are left out.
@(test)
pitch_xcorr_matches_reference :: proc(t: ^testing.T) {
	x: [1024]f32
	y: [2048]f32
	got: [512]f32
	rng := Lcg{17}
	lens := [?]i32{240, 480, 237, 64, 1000, 3}
	lags := [?]i32{147, 294, 5, 33, 40, 8, 31, 32, 7, 300, 36}
	for c in 0 ..< 120 {
		for &v in x do v = lcg_next(&rng) * (c % 3 == 0 ? 3000 : 0.37)
		for &v in y do v = lcg_next(&rng) * (c % 5 == 0 ? 20000 : 1.3)
		n, max_pitch := lens[c % len(lens)], lags[c % len(lags)]
		dsp.rnn_pitch_xcorr(&x[0], &y[0], &got[0], n, max_pitch)
		for lag in 0 ..< int(max_pitch) &~ 3 {
			sum: f32
			for j in 0 ..< int(n) do sum = intrinsics.fused_mul_add(x[j], y[lag + j], sum)
			if transmute(u32)sum != transmute(u32)got[lag] {
				testing.expectf(t, false, "len %d, %d lags, lag %d: got %v, reference %v", n, max_pitch, lag, got[lag], sum)
				return
			}
		}
	}
}

same_or_both_nan :: proc(a, b: f32) -> bool {
	return transmute(u32)a == transmute(u32)b || (math.is_nan(a) && math.is_nan(b))
}

// NaN and infinity from a broken driver: max and clamp depend on operand order there, and the
// wide loops must still agree with the plain ones, peaks included.
@(test)
chain_matches_reference_nan :: proc(t: ^testing.T) {
	bad := [?]f32{math.nan_f32(), math.inf_f32(1), math.inf_f32(-1), -math.nan_f32()}
	for with_stages in ([2]bool{false, true}) {
		for at in 0 ..< 13 {
			p := dsp.params_default()
			p.ns_on = false
			if !with_stages {
				p.highpass_on, p.gate_on, p.comp_on, p.limiter_on = false, false, false, false
				for &b in p.eq do b.kind = .Off
			}
			a, b: dsp.Chain
			dsp.chain_init(&a, &p, FS)
			dsp.chain_init(&b, &p, FS)
			rng := Lcg{5}
			buf_a, buf_b: [61]f32
			for blk in 0 ..< 4 {
				for &s in buf_a do s = 0.4 * lcg_next(&rng)
				if blk == 1 do buf_a[at * 4 + blk] = bad[at % len(bad)]
				buf_b = buf_a
				dsp.chain_process(&a, buf_a[:])
				ref_chain(&b, buf_b[:])
				for i in 0 ..< len(buf_a) {
					if !same_or_both_nan(buf_a[i], buf_b[i]) {
						testing.expectf(t, false, "stages %v, bad sample at %d, block %d +%d: got %v, reference %v", with_stages, at, blk, i, buf_a[i], buf_b[i])
						return
					}
				}
				sa, sb := dsp.chain_stats(&a), dsp.chain_stats(&b)
				ok := same_or_both_nan(sa.in_peak, sb.in_peak) && same_or_both_nan(sa.out_peak, sb.out_peak) &&
				      same_or_both_nan(sa.gate_gain, sb.gate_gain) && same_or_both_nan(sa.comp_gr_db, sb.comp_gr_db) &&
				      same_or_both_nan(sa.limiter_gr_db, sb.limiter_gr_db)
				testing.expectf(t, ok, "stages %v, bad sample at %d, block %d: stats %v, reference %v", with_stages, at, blk, sa, sb)
			}
		}
	}
}
