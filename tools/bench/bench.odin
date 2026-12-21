package bench

import "core:fmt"
import "core:math"
import "core:os"
import "core:time"

import "../../audio"
import "../../dsp"
import "../../shared"

// Timings for the DSP chain and the startup pieces that run without audio devices.
// `bench` prints them; `bench dump <file>` writes the chain's output for a fixed input, to compare
// for another build to compare against with `bench check <file>`. `bench dsp|startup` runs one part.

FS    :: f32(dsp.SAMPLE_RATE)
BLOCK :: 480

Lcg :: struct { s: u32 }
lcg_next :: proc(r: ^Lcg) -> f32 {
	r.s = r.s * 1664525 + 1013904223
	return f32(r.s >> 8) / f32(1 << 23) - 1
}

// Speech-like: a voiced tone plus noise in syllable bursts, with pauses, so the gate opens and
// closes and the compressor and limiter both work.
SIGNAL_BLOCKS :: 400
signal: [SIGNAL_BLOCKS * BLOCK]f32

signal_make :: proc() {
	rng := Lcg{7}
	for &s, i in signal {
		t := f32(i) / FS
		syll := math.sin(2 * math.PI * 3.1 * t)
		env := max(syll, 0) * (math.mod(t, 2.0) < 1.4 ? 1 : 0)
		loud: f32 = math.mod(t, 1.3) < 0.2 ? 1.6 : 0.5
		s = env * loud * (0.6 * math.sin(2 * math.PI * 180 * t) + 0.25 * math.sin(2 * math.PI * 2400 * t) + 0.15 * lcg_next(&rng))
		s += 0.002 * lcg_next(&rng)
	}
}

Case :: struct {
	name: string,
	ns:   bool,
	edit: proc(p: ^dsp.Params),
}

cases := []Case{
	{"chain, RNNoise on", true, proc(p: ^dsp.Params) {}},
	{"chain, RNNoise off", false, proc(p: ^dsp.Params) { p.ns_on = false }},
	{"chain, RNNoise off, 4 EQ bands", false, proc(p: ^dsp.Params) { p.ns_on = false; p.eq[3] = {.Low_Shelf, 120, 0.8, 2} }},
	{"gains, peaks and clamp only", false, proc(p: ^dsp.Params) { all_off(p) }},
	{"+ high-pass", false, proc(p: ^dsp.Params) { all_off(p); p.highpass_on = true }},
	{"+ gate", false, proc(p: ^dsp.Params) { all_off(p); p.gate_on = true }},
	{"+ EQ (3 bands)", false, proc(p: ^dsp.Params) { d := dsp.params_default(); all_off(p); p.eq = d.eq }},
	{"+ compressor", false, proc(p: ^dsp.Params) { all_off(p); p.comp_on = true }},
	{"+ limiter", false, proc(p: ^dsp.Params) { all_off(p); p.limiter_on = true }},
	{"bypass", false, proc(p: ^dsp.Params) { p.bypass = true }},
}

all_off :: proc(p: ^dsp.Params) {
	p.ns_on, p.highpass_on, p.gate_on, p.comp_on, p.limiter_on = false, false, false, false, false
	for &b in p.eq do b.kind = .Off
}

// One pass of the signal through a fresh chain. Returns the seconds spent in chain_process.
chain_pass :: proc(c: Case, ns: ^dsp.Denoise_State, out: []f32) -> f64 {
	p := dsp.params_default()
	c.edit(&p)
	ch: dsp.Chain
	dsp.chain_init(&ch, &p, FS, c.ns ? ns : nil)
	dsp.flush_denormals()
	buf: [BLOCK]f32
	total: time.Duration
	for b in 0 ..< SIGNAL_BLOCKS {
		copy(buf[:], signal[b * BLOCK:][:BLOCK])
		t0 := time.tick_now()
		dsp.chain_process(&ch, buf[:])
		total += time.tick_since(t0)
		if out != nil do copy(out[b * BLOCK:], buf[:])
	}
	return time.duration_seconds(total)
}

bench_dsp :: proc() {
	fmt.println("DSP, per 480-frame block (10 ms of audio), best of 9 passes")
	ns := dsp.rnnoise_create(nil)
	defer dsp.rnnoise_destroy(ns)
	for c in cases {
		best := max(f64)
		for _ in 0 ..< 9 do best = min(best, chain_pass(c, ns, nil))
		us := best / SIGNAL_BLOCKS * 1e6
		fmt.printf("  %-34s %s us   %.4f%% of real time\n", c.name, right(us, 3), us / 10_000 * 100)
	}
}

dump :: proc(path: string) {
	ns := dsp.rnnoise_create(nil)
	out := make([]f32, len(cases) * len(signal))
	for c, i in cases do chain_pass(c, ns, out[i * len(signal):][:len(signal)])
	bytes := ([^]u8)(raw_data(out))[:len(out) * 4]
	if err := os.write_entire_file(path, bytes); err != nil {
		fmt.eprintln("couldn't write", path)
		os.exit(1)
	}
	fmt.printf("wrote %d samples (%d cases) to %s\n", len(out), len(cases), path)
}

// Compares this build's output with a dump from another build. Exits 1 on any difference.
check :: proc(path: string) {
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil || len(bytes) != len(cases) * len(signal) * 4 {
		fmt.eprintln("couldn't read", path, "or it is from a different set of cases")
		os.exit(1)
	}
	want := ([^]f32)(raw_data(bytes))[:len(bytes) / 4]
	ns := dsp.rnnoise_create(nil)
	got := make([]f32, len(signal))
	failed := false
	for c, i in cases {
		chain_pass(c, ns, got)
		differ := 0
		worst: f32
		for g, j in got {
			w := want[i * len(signal) + j]
			if transmute(u32)g != transmute(u32)w do differ += 1
			worst = max(worst, abs(g - w))
		}
		fmt.printf("  %-34s %d of %d samples differ, largest difference %g\n", c.name, differ, len(got), worst)
		failed |= differ != 0
	}
	if failed do os.exit(1)
	fmt.println("identical, bit for bit")
}

REPS :: 7

// A float right-aligned in nine columns.
right :: proc(v: f64, decimals: int) -> string {
	s := fmt.tprintf("%.*f", decimals, v)
	pad := "         "
	return fmt.tprintf("%s%s", pad[:max(9 - len(s), 0)], s)
}

g_engine:   audio.Engine
g_exchange: shared.Param_Exchange
g_meters:   shared.Meters
g_devices:  audio.Device_List

// The parts of startup that run without a window or an open audio device, in startup order.
// Opening the devices and creating the window are not here: they need the real thing.
bench_startup :: proc() {
	fmt.println("Startup pieces (no window, no audio stream)")
	ms :: proc(t0: time.Tick) -> string { return right(time.duration_milliseconds(time.tick_since(t0)), 3) }

	t0 := time.tick_now()
	slept_hz, _ := time.tsc_frequency(50 * time.Millisecond)
	fmt.printf("  %-44s %s ms   (how the cycle counter's rate was measured before)\n", "time.tsc_frequency(50 ms)", ms(t0))

	t0 = time.tick_now()
	ok := audio.engine_init(&g_engine, &g_exchange, &g_meters)
	fmt.printf("  %-44s %s ms\n", "engine_init: RNNoise state, WASAPI context", ms(t0))
	if ok {
		t0 = time.tick_now()
		audio.engine_enumerate(&g_engine, &g_devices)
		fmt.printf("  %-44s %s ms\n", "device enumeration", ms(t0))
	}
	t0 = time.tick_now()
	audio.tsc_measure(&g_engine)
	fmt.printf("  %-44s %s ms   (%d Hz; sleeping gave %d Hz)\n", "cycle counter rate from two readings", ms(t0), g_engine.tsc_hz, slept_hz)
	audio.engine_shutdown(&g_engine)
}

main :: proc() {
	signal_make()
	if len(os.args) == 3 && os.args[1] == "dump" {
		dump(os.args[2])
		return
	}
	if len(os.args) == 3 && os.args[1] == "check" {
		check(os.args[2])
		return
	}
	only := len(os.args) == 2 ? os.args[1] : ""
	switch only {
	case "dsp":     bench_dsp(); return
	case "startup": bench_startup(); return
	}
	bench_dsp()
	bench_startup()
}
