package bench

import "core:fmt"
import "core:math"
import "core:os"
import "core:time"

import "../../audio"
import "../../dsp"
import "../../shared"
import "../../ui"

// Timings for the DSP chain, the UI, glyphs and the startup pieces that run without audio devices.
// `bench` prints them; `bench dump <file>` writes the chain's output for a fixed input, to compare
// for another build to compare against with `bench check <file>`. `bench dsp|ui|glyphs|startup` runs one part.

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

Stage :: struct {
	canvas: ui.Canvas,
	pixels: []u32,
	gc:     ^ui.Glyph_Cache,
	fonts:  ui.Fonts,
	u:      ui.Ui,
	panel:  ui.Panel,
	params: dsp.Params,
	model:  ui.Panel_Model,
	mon_on: bool,
	mon_db: f32,
}

CAPTURE  := []string{"Default", "Microphone (USB Audio Device — Yeti Stereo Microphone)", "Headset Microphone (Arctis 7)", "Line In (Realtek(R) Audio)"}
PLAYBACK := []string{"VB-Cable (auto)", "CABLE Input (VB-Audio Virtual Cable)", "Speakers (Realtek(R) Audio)", "Headphones (Arctis 7 Game)"}
MONITOR  := []string{"Default output", "Speakers (Realtek(R) Audio)", "Headphones (Arctis 7 Game)"}

stage_make :: proc(st: ^Stage, scale: f32, dark: bool, page: ui.Page, popup: ui.Popup) {
	w, h := i32(ui.PANEL_W * scale + 0.5), i32(ui.PANEL_H * scale + 0.5)
	st.pixels = make([]u32, w * h)
	st.canvas = {px = raw_data(st.pixels), w = w, h = h}
	ui.canvas_full_clip(&st.canvas)
	st.gc = new(ui.Glyph_Cache)
	st.canvas.rec = new(ui.Recorder)
	ui.fonts_init(&st.fonts, scale)
	st.u = {c = &st.canvas, gc = st.gc, f = &st.fonts, th = ui.theme_make(dark), s = scale, mx = -1, my = -1}
	ui.panel_init(&st.panel)
	st.panel.page, st.panel.popup = page, popup
	st.params = dsp.params_default()
	st.mon_db = dsp.MONITOR_DB_DEFAULT
	st.model = {
		params = &st.params, capture = CAPTURE, playback = PLAYBACK, capture_sel = 1,
		status = "Running, 48 kHz, 10 ms", status_kind = .Ok,
	}
	st.model.monitor = {on = &st.mon_on, volume_db = &st.mon_db, devices = MONITOR, sel = 2}
}

// Meter readings as speech would give them: different every tick.
stats_moving :: proc(i: int) -> dsp.Chain_Stats {
	a := abs(math.sin(f32(i) * 0.37))
	return {in_peak = 0.02 + 0.5 * a, out_peak = 0.03 + 0.45 * a, gate_gain = 1, comp_gr_db = 9 * a, vad = 0.9}
}

// A frame as the host renders one: recorded, then only what changed is repainted.
// Returns the pixels repainted.
frame :: proc(st: ^Stage) -> int {
	ui.canvas_begin(&st.canvas)
	ui.panel_frame(&st.u, &st.panel, &st.model)
	dirty := ui.canvas_end(&st.canvas)
	px := 0
	for d in dirty.rects[:dirty.n] do px += int(d.x1 - d.x0) * int(d.y1 - d.y0)
	return px
}

// Every pixel: what the first frame, a page switch at worst, or a DPI change costs.
full_frame :: proc(st: ^Stage) -> int {
	ui.recorder_invalidate(st.canvas.rec)
	st.model.stats_new = false
	return frame(st)
}

// What the host does on a meter timer tick.
meter_tick :: proc(st: ^Stage, stats: dsp.Chain_Stats) -> int {
	st.model.stats, st.model.stats_new, st.model.dt = stats, true, 1.0 / 30
	return frame(st)
}

mouse_frame :: proc(st: ^Stage, x, y: f32) -> int {
	st.model.stats_new = false
	st.u.mx, st.u.my = x, y
	return frame(st)
}

REPS :: 7

Run :: struct {
	us:     f64, // best average frame time
	pixels: int, // average pixels repainted per frame
}

report :: proc(name: string, r: Run, total: int) {
	fmt.printf("  %-40s %s us   %s%% of the window repainted\n", name, right(r.us, 1), right(100 * f64(r.pixels) / f64(total), 2))
}

// A float right-aligned in nine columns.
right :: proc(v: f64, decimals: int) -> string {
	s := fmt.tprintf("%.*f", decimals, v)
	pad := "         "
	return fmt.tprintf("%s%s", pad[:max(9 - len(s), 0)], s)
}

bench_ui :: proc(scale: f32) {
	fmt.printf("UI at %.0fx, best of %d runs\n", scale, REPS)
	Shot :: struct { name: string, page: ui.Page, popup: ui.Popup }
	shots := []Shot{
		{"full redraw, main", .Main, .None},
		{"full redraw, advanced", .Advanced, .None},
		{"full redraw, device popup", .Main, .Playback},
		{"full redraw, monitor", .Monitor, .None},
		{"full redraw, shortcuts", .Shortcuts, .None},
	}
	total: int
	for shot in shots {
		st: Stage
		stage_make(&st, scale, true, shot.page, shot.popup)
		total = len(st.pixels)
		for i in 0 ..< 40 do meter_tick(&st, stats_moving(i))
		N :: 60
		r := Run{us = max(f64)}
		for _ in 0 ..< REPS {
			t0 := time.tick_now()
			for _ in 0 ..< N do r.pixels = full_frame(&st)
			r.us = min(r.us, time.duration_microseconds(time.tick_since(t0)) / N)
		}
		report(shot.name, r, total)
	}

	// Mouse frames. Before the Recorder each of these was a full redraw of the page.
	Move :: struct { name: string, page: ui.Page, a, b: [2]f32, drag: bool }
	moves := []Move{
		{"mouse moves over nothing, main", .Main, {300, 508}, {320, 510}, false},
		{"mouse moves over nothing, advanced", .Advanced, {300, 508}, {320, 510}, false},
		{"mouse on and off a slider, main", .Main, {400, 166}, {400, 508}, false},
		{"dragging a slider, main", .Main, {380, 166}, {470, 166}, true},
	}
	for mv in moves {
		st: Stage
		stage_make(&st, scale, true, mv.page, .None)
		full_frame(&st)
		if mv.drag {
			st.u.down, st.u.pressed = true, true
			mouse_frame(&st, mv.a.x, mv.a.y)
		}
		N :: 200
		r := Run{us = max(f64)}
		for _ in 0 ..< REPS {
			px := 0
			t0 := time.tick_now()
			for i in 0 ..< N {
				p := i % 2 == 0 ? mv.b : mv.a
				px += mouse_frame(&st, p.x, p.y)
			}
			r.us = min(r.us, time.duration_microseconds(time.tick_since(t0)) / N)
			r.pixels = px / N
		}
		report(mv.name, r, total)
	}

	for page in ([2]ui.Page{.Main, .Advanced}) {
		st: Stage
		stage_make(&st, scale, true, page, .None)
		full_frame(&st)
		N :: 300
		r := Run{us = max(f64)}
		for _ in 0 ..< REPS {
			px := 0
			t0 := time.tick_now()
			for i in 0 ..< N do px += meter_tick(&st, stats_moving(i))
			r.us = min(r.us, time.duration_microseconds(time.tick_since(t0)) / N)
			r.pixels = px / N
		}
		report(page == .Main ? "meter tick, levels moving, main" : "meter tick, levels moving, advanced", r, total)

		// Silence: the levels sit at the floor and nothing on the meter changes.
		if page != .Main do continue
		for _ in 0 ..< 200 do meter_tick(&st, {gate_gain = 1, vad = 0.01})
		r = Run{us = max(f64)}
		for _ in 0 ..< REPS {
			px := 0
			t0 := time.tick_now()
			for _ in 0 ..< N do px += meter_tick(&st, {gate_gain = 1, vad = 0.01})
			r.us = min(r.us, time.duration_microseconds(time.tick_since(t0)) / N)
			r.pixels = px / N
		}
		report("meter tick, silence, main", r, total)
	}
}

ASCII :: " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"
LABEL :: "Noise suppression"

bench_glyphs :: proc(scale: f32) {
	fmt.printf("Glyphs at %.0fx\n", scale)
	st: Stage
	stage_make(&st, scale, true, .Main, .None)
	fonts := [?]^ui.Font{&st.fonts.body, &st.fonts.strong, &st.fonts.caption, &st.fonts.small, &st.fonts.small_strong, &st.fonts.title}

	// Cold: every lookup rasterizes.
	best := max(f64)
	for _ in 0 ..< REPS {
		ui.glyph_cache_reset(st.gc)
		t0 := time.tick_now()
		for f in fonts do ui.text_width(st.gc, f, ASCII)
		best = min(best, time.duration_microseconds(time.tick_since(t0)) / f64(len(fonts) * len(ASCII)))
	}
	fmt.printf("  %-34s %s us per glyph\n", "rasterize (cache miss)", right(best, 2))

	N :: 20_000
	best = max(f64)
	for _ in 0 ..< REPS {
		t0 := time.tick_now()
		w: f32
		for _ in 0 ..< N do w += ui.text_width(st.gc, &st.fonts.body, LABEL)
		best = min(best, f64(time.duration_nanoseconds(time.tick_since(t0))) / f64(N * len(LABEL)))
	}
	fmt.printf("  %-34s %s ns per glyph\n", "measure (cache hit)", right(best, 2))

	best = max(f64)
	for _ in 0 ..< REPS {
		t0 := time.tick_now()
		for _ in 0 ..< N do ui.draw_label(&st.canvas, st.gc, &st.fonts.body, 40 * scale, 100 * scale, LABEL, st.u.th.text)
		best = min(best, f64(time.duration_nanoseconds(time.tick_since(t0))) / N)
	}
	fmt.printf("  %-34s %s ns per 17-glyph label\n", "draw label (cache hit)", right(best, 1))

	// Cache behaviour over every page: glyphs rasterized on first sight, none after.
	ui.glyph_cache_reset(st.gc)
	pages := [?]ui.Page{.Main, .Advanced, .Monitor, .Shortcuts}
	first, later: int
	for pass in 0 ..< 3 {
		for page in pages {
			before := st.gc.count
			st.panel.page = page
			full_frame(&st)
			if pass == 0 do first += st.gc.count - before
			else do later += st.gc.count - before
		}
	}
	rows := int(st.gc.shelf_y + st.gc.shelf_h)
	fmt.printf("  all pages: %d glyphs rasterized on the first pass, %d on later passes; %d of %d slots, %d of %d atlas rows\n",
		first, later, st.gc.count, ui.GLYPH_SLOTS, rows, ui.ATLAS)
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

	for scale in ([2]f32{1, 2}) {
		best_fonts, best_frame := max(f64), max(f64)
		for _ in 0 ..< REPS {
			st: Stage
			stage_make(&st, scale, true, .Main, .None)
			t0 = time.tick_now()
			ui.fonts_init(&st.fonts, scale)
			best_fonts = min(best_fonts, time.duration_milliseconds(time.tick_since(t0)))
			ui.glyph_cache_reset(st.gc)
			t0 = time.tick_now()
			full_frame(&st)
			best_frame = min(best_frame, time.duration_milliseconds(time.tick_since(t0)))
		}
		fmt.printf("  %-44s %s ms\n", fmt.tprintf("fonts_init at %.0fx", scale), right(best_fonts, 3))
		fmt.printf("  %-44s %s ms\n", fmt.tprintf("first frame at %.0fx, empty glyph cache", scale), right(best_frame, 3))
	}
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
	case "ui":      bench_ui(1); bench_ui(2); return
	case "glyphs":  bench_glyphs(1); bench_glyphs(2); return
	case "startup": bench_startup(); return
	}
	bench_dsp()
	bench_ui(1)
	bench_ui(2)
	bench_glyphs(1)
	bench_glyphs(2)
	bench_startup()
}
