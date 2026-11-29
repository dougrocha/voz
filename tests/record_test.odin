package tests

import "core:math"
import "core:testing"

import "../dsp"
import "../ui"

// Dirty-rect rendering must show exactly what a full redraw shows. Three panels get the same
// input. One draws every frame straight to its canvas, as voz did before the Recorder. One
// records and is told every frame that its canvas is stale, so it redraws in full. One records
// and repaints only what canvas_end finds changed. A fourth buffer stands in for the window:
// it only ever receives the region canvas_end reports, as the host's blit does.
//
// All must match after every frame. The one exception is the last row and column at a
// fractional scale, where the background covers half a pixel: drawn straight, those pixels
// creep toward their final colour over several frames, and the Recorder settles them at once.
// There the direct canvas is left out, and the two recorded ones must still agree.

Rig :: struct {
	pixels: []u32,
	canvas: ui.Canvas,
	gc:     ^ui.Glyph_Cache,
	fonts:  ui.Fonts,
	u:      ui.Ui,
	panel:  ui.Panel,
	params: dsp.Params,
	mon_on: bool,
	mon_db: f32,
}

RIG_CAPTURE  := []string{"Default", "Microphone (USB Audio Device — Yeti Stereo Microphone)", "Headset Microphone (Arctis 7)", "Line In (Realtek(R) Audio)"}
RIG_PLAYBACK := []string{"VB-Cable (auto)", "CABLE Input (VB-Audio Virtual Cable)", "Speakers (Realtek(R) Audio)", "Headphones (Arctis 7 Game)"}
RIG_MONITOR  := []string{"Default output", "Speakers (Realtek(R) Audio)", "Headphones (Arctis 7 Game)"}

rig_make :: proc(r: ^Rig, scale: f32) {
	w, h := i32(ui.PANEL_W * scale + 0.5), i32(ui.PANEL_H * scale + 0.5)
	r.pixels = make([]u32, w * h)
	r.canvas = {px = raw_data(r.pixels), w = w, h = h}
	ui.canvas_full_clip(&r.canvas)
	r.gc = new(ui.Glyph_Cache)
	ui.fonts_init(&r.fonts, scale)
	r.u = {c = &r.canvas, gc = r.gc, f = &r.fonts, th = ui.theme_make(true), s = scale, mx = -1, my = -1}
	ui.panel_init(&r.panel)
	r.params = dsp.params_default()
	r.mon_db = dsp.MONITOR_DB_DEFAULT
}

rig_free :: proc(r: ^Rig) {
	delete(r.pixels)
	free(r.gc)
}

Step :: struct {
	mx, my:  f32,
	down, pressed, released: bool,
	wheel:   f32,
	stats:   dsp.Chain_Stats,
	tick:    bool,
	dark:    bool,
	status:  int,
	muted:   bool,
}

// One frame. Applies what the panel asks for the way the host does, enough to move between
// pages, open popups and change settings.
rig_frame :: proc(r: ^Rig, s: Step, capture_sel, playback_sel: ^int) {
	r.u.th = ui.theme_make(s.dark)
	r.u.mx, r.u.my = s.mx, s.my
	r.u.down, r.u.pressed, r.u.released, r.u.wheel = s.down, s.pressed, s.released, s.wheel
	statuses := [?]string{"Running, 48 kHz, 10 ms", "No microphone found.", "VB-Cable not found. Install it, or pick an output."}
	m := ui.Panel_Model{
		params = &r.params, capture = RIG_CAPTURE, playback = RIG_PLAYBACK,
		capture_sel = capture_sel^, playback_sel = playback_sel^,
		status = statuses[s.status], status_kind = s.status == 0 ? .Ok : .Error,
		muted = s.muted,
		stats = s.stats, stats_new = s.tick, dt = 1.0 / 30,
	}
	m.monitor = {on = &r.mon_on, volume_db = &r.mon_db, devices = RIG_MONITOR, sel = 2}
	if r.mon_on do m.monitor.status = "On"
	res := ui.panel_frame(&r.u, &r.panel, &m)
	if res.capture >= 0 do capture_sel^ = res.capture
	if res.playback >= 0 do playback_sel^ = res.playback
}

// Somewhere a control is, most of the time: the right column's rows, the title bar, the meter.
rand_point :: proc(rng: ^Lcg) -> (x, y: f32) {
	switch int(unit(rng) * 8) {
	case 0: return 16 + unit(rng) * 160, 44 + unit(rng) * 458   // meter
	case 1: return 400 + unit(rng) * 240, unit(rng) * 44         // title bar buttons
	case 2: return unit(rng) * ui.PANEL_W, unit(rng) * ui.PANEL_H
	case 3: return -1, -1                                        // left the window
	}
	return 188 + unit(rng) * 436, 44 + unit(rng) * 440
}

record_run :: proc(t: ^testing.T, scale: f32, frames: int, seed: u32, limit: int) {
	direct, stale, inc: Rig
	rig_make(&direct, scale)
	rig_make(&stale, scale)
	rig_make(&inc, scale)
	defer rig_free(&direct)
	defer rig_free(&stale)
	defer rig_free(&inc)
	stale_rec, inc_rec := new(ui.Recorder), new(ui.Recorder)
	defer free(stale_rec)
	defer free(inc_rec)
	stale_rec.limit, inc_rec.limit = limit, limit
	stale.canvas.rec, inc.canvas.rec = stale_rec, inc_rec
	window := make([]u32, len(inc.pixels))
	defer delete(window)
	w := int(inc.canvas.w)
	// Pixels the background covers completely; beyond them is the half-covered edge.
	cover_w, cover_h := int(math.floor(ui.PANEL_W * scale)), int(math.floor(ui.PANEL_H * scale))

	rng := Lcg{seed}
	step: Step
	step.mx, step.my = -1, -1
	step.dark = true
	sel: [3][2]int
	for &s in sel do s = {1, 0}
	unchanged := 0
	for f in 0 ..< frames {
		step.pressed, step.released, step.wheel, step.tick = false, false, 0, false
		// A meter tick, a mouse move, a press or release, a scroll; now and then a new theme,
		// status line or mute state. Several frames in a row change nothing at all.
		switch k := int(unit(&rng) * 20); k {
		case 0 ..< 6:
			step.tick = true
			level := unit(&rng) < 0.3 ? 0 : unit(&rng)
			step.stats = {in_peak = level * 0.9, out_peak = level * 0.7, gate_gain = 1, comp_gr_db = level * 14, limiter_gr_db = unit(&rng) < 0.1 ? 3 : 0, vad = unit(&rng)}
		case 6 ..< 11:
			step.mx, step.my = rand_point(&rng)
		case 11:
			step.mx += math.round(lcg_next(&rng) * 6); step.my += math.round(lcg_next(&rng) * 6)
		case 12, 13:
			if !step.down { step.down, step.pressed = true, true }
			else { step.down, step.released = false, true }
		case 14:
			step.wheel = unit(&rng) < 0.5 ? 1 : -1
		case 15:
			if unit(&rng) < 0.2 do step.dark = !step.dark
			else if unit(&rng) < 0.3 do step.status = int(unit(&rng) * 3)
			else if unit(&rng) < 0.3 do step.muted = !step.muted
		case 16:
			// Straight to a page or popup: the walk would rarely find its way there.
			page := ui.Page(int(unit(&rng) * 4))
			popup := unit(&rng) < 0.3 ? ui.Popup(int(unit(&rng) * 4)) : ui.Popup.None
			if popup == .Monitor do page = .Monitor
			else if popup != .None do page = .Main
			for r in ([?]^Rig{&direct, &stale, &inc}) do r.panel.page, r.panel.popup = page, popup
		}

		ui.canvas_full_clip(&direct.canvas)
		rig_frame(&direct, step, &sel[0][0], &sel[0][1])

		ui.recorder_invalidate(stale_rec)
		ui.canvas_begin(&stale.canvas)
		rig_frame(&stale, step, &sel[1][0], &sel[1][1])
		ui.canvas_end(&stale.canvas)

		ui.canvas_begin(&inc.canvas)
		rig_frame(&inc, step, &sel[2][0], &sel[2][1])
		dirty := ui.canvas_end(&inc.canvas)
		for d in dirty.rects[:dirty.n] {
			for y in d.y0 ..< d.y1 {
				row := int(y) * w
				copy(window[row + int(d.x0):row + int(d.x1)], inc.pixels[row + int(d.x0):row + int(d.x1)])
			}
		}
		if dirty.n == 0 do unchanged += 1

		for px, i in inc.pixels {
			x, y := i % w, i / w
			edge := x >= cover_w || y >= cover_h
			if px != stale.pixels[i] || px != window[i] || (!edge && px != direct.pixels[i]) {
				testing.expectf(t, false, "scale %v, frame %d, pixel (%d, %d): %x repainting what changed, %x in the window, %x redrawn in full, %x drawn directly",
					scale, f, x, y, px, window[i], stale.pixels[i], direct.pixels[i])
				return
			}
		}
	}
	// The point of it: some frames must have needed no painting at all.
	testing.expectf(t, limit > 0 || unchanged > frames / 20, "scale %v: only %d of %d frames were left unpainted", scale, unchanged, frames)
}


@(test)
dirty_rects_match_full_redraw :: proc(t: ^testing.T) {
	record_run(t, 1, 400, 31, 0)
	record_run(t, 1.25, 150, 32, 0)
	record_run(t, 2, 120, 33, 0)
}

// A frame with more commands than the list holds is drawn directly, and still matches.
@(test)
dirty_rects_spill :: proc(t: ^testing.T) {
	record_run(t, 1, 150, 34, 150)
	record_run(t, 1.5, 100, 35, 40)
}
