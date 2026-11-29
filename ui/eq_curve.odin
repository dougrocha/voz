package ui

import "core:math"

import "../dsp"

EQ_F_MIN :: f32(20)
EQ_F_MAX :: f32(20_000)
EQ_DB    :: f32(12) // the graph spans ±EQ_DB, the same range the config allows

@(private) PEAK_Q_MIN, PEAK_Q_MAX   :: f32(0.3), f32(8)
@(private) SHELF_S_MIN, SHELF_S_MAX :: f32(0.3), f32(1) // shelf slope above 1 overshoots
@(private) NODE_R :: 8
@(private) EQ_CURVE_COLS :: 2048

// The curve as last drawn: one height per physical column, and what it was worked out from.
Eq_Curve :: struct {
	ok:    bool,
	eq:    [dsp.EQ_BANDS]dsp.EQ_Band,
	hp_on: bool,
	hp_hz: f32,
	r:     Rect,
	s:     f32,
	cols:  int,
	y:     [EQ_CURVE_COLS]f32,
}

@(private, rodata) BAND_NUMS := [dsp.EQ_BANDS]string{"1", "2", "3", "4"}
@(private, rodata) DECADE_LABELS := [3]string{"100 Hz", "1 kHz", "10 kHz"}

@(private)
freq_x :: proc "contextless" (r: Rect, f: f32) -> f32 {
	return r.x + r.w * log_pos(f)
}

@(private)
x_freq :: proc "contextless" (r: Rect, x: f32) -> f32 {
	return EQ_F_MIN * math.exp(clamp((x - r.x) / r.w, 0, 1) * math.ln(EQ_F_MAX / EQ_F_MIN))
}

@(private)
gain_y :: proc "contextless" (r: Rect, db: f32) -> f32 {
	return r.y + r.h * (0.5 - db / (2 * EQ_DB))
}

// Coarser steps as frequency grows, so a drag lands on 80, 250, 3000 rather than 3017.
@(private)
round_freq :: proc "contextless" (f: f32) -> f32 {
	step: f32 = f < 100 ? 1 : (f < 1000 ? 5 : (f < 10_000 ? 50 : 100))
	return clamp(math.round(f / step) * step, EQ_F_MIN, EQ_F_MAX)
}

// The combined response of the enabled bands and the high-pass, with a draggable point per band.
// Drag a point for frequency and gain; scroll over it for width. Returns true when params changed.
eq_graph :: proc(ui: ^Ui, r: Rect, pr: ^dsp.Params, sel: ^int) -> (changed: bool) {
	th := &ui.th
	s := ui.s
	FS :: f32(dsp.SAMPLE_RATE)

	for &b, i in pr.eq {
		if b.kind == .Off do continue
		x, y := freq_x(r, b.freq_hz), gain_y(r, b.gain_db)
		it := interact(ui, u32(Ctl.EQ0) + u32(i), {x - NODE_R - 8, y - NODE_R - 8, 2 * NODE_R + 16, 2 * NODE_R + 16})
		if it.hover || it.held do sel^ = i
		// Double-click puts the band back to its default.
		if it.hover && ui.double && reset_live != nil {
			b = reset_defaults.eq[i]
			ui.active = 0
			changed = true
		} else if it.held {
			f := round_freq(x_freq(r, ui.mx))
			g := clamp(math.round((0.5 - (ui.my - r.y) / r.h) * 2 * EQ_DB * 2) / 2, -EQ_DB, EQ_DB)
			if f != b.freq_hz || g != b.gain_db { b.freq_hz, b.gain_db = f, g; changed = true }
		} else if it.hover && ui.wheel != 0 {
			if b.kind == .Peaking {
				b.q = clamp(math.round(b.q * math.pow(f32(1.15), ui.wheel) * 10) / 10, PEAK_Q_MIN, PEAK_Q_MAX)
			} else {
				b.q = clamp(math.round((b.q + ui.wheel * 0.05) * 100) / 100, SHELF_S_MIN, SHELF_S_MAX)
			}
			changed = true
		}
	}

	p := S(ui, r)
	if cl := ui.c.clip; p.x >= f32(cl.x1) || p.x + p.w <= f32(cl.x0) || p.y >= f32(cl.y1) || p.y + p.h <= f32(cl.y0) do return // a meter tick: nothing here to repaint
	fill_rrect(ui.c, p, CTRL_RADIUS * s, th.meter_bg)
	grid  := mix(th.meter_bg, th.text, th.dark ? 0.035 : 0.05)
	major := mix(th.meter_bg, th.text, th.dark ? 0.10 : 0.13)
	for f in ([?]f32{50, 200, 500, 2000, 5000}) do fill_rect(ui.c, {math.round(freq_x(r, f) * s), p.y, 1, p.h}, grid)
	for f, i in ([?]f32{100, 1000, 10_000}) {
		x := math.round(freq_x(r, f) * s)
		fill_rect(ui.c, {x, p.y, 1, p.h}, major)
		label(ui, &ui.f.small, x / s + 4, r.y + r.h - 9, DECADE_LABELS[i], th.sub)
	}
	for db in ([?]f32{-6, 6}) do fill_rect(ui.c, {p.x, math.round(gain_y(r, db) * s), p.w, 1}, grid)
	y0 := math.round(gain_y(r, 0) * s)
	fill_rect(ui.c, {p.x, y0, p.w, max(math.round(1.5 * s), 1)}, major) // the cut/boost line, heavier than the grid
	// Every label just above its line; +12 and −12 sit on the edges.
	label(ui, &ui.f.small, r.x + 8, r.y + 10, "+12 dB", th.sub)
	label(ui, &ui.f.small, r.x + 8, gain_y(r, 6) - 8, "+6", th.sub)
	label(ui, &ui.f.small, r.x + 8, y0 / s - 8, "0", th.sub)
	label(ui, &ui.f.small, r.x + 8, gain_y(r, -6) - 8, "−6", th.sub)
	label(ui, &ui.f.small, r.x + 8, r.y + r.h - 10, "−12", th.sub)

	// The curve: one response sample per physical column, filled toward 0 dB, then stroked.
	// The heights are kept from frame to frame: they only change with the bands, the high-pass
	// or the graph's place, and each one costs a sin and a log per band.
	kept := &ui.eq_curve
	fresh := kept.ok && kept.eq == pr.eq && kept.hp_on == pr.highpass_on && kept.hp_hz == pr.highpass_hz && kept.r == r && kept.s == s
	coefs: [dsp.EQ_BANDS + 1]dsp.Biquad_Coefs
	n := 0
	if !fresh {
		for b in pr.eq do if c, on := dsp.band_coefs(FS, b); on { coefs[n] = c; n += 1 }
		if pr.highpass_on { coefs[n] = dsp.coefs_highpass(FS, pr.highpass_hz, 0.7071); n += 1 }
		kept.cols = 0
	}

	top, bot := p.y + 2 * s, p.y + p.h - 2 * s
	fill_col := with_alpha(th.accent, th.dark ? 0.08 : 0.07)
	px, py: f32
	col := 0
	for x := p.x; x < p.x + p.w; x += 1 {
		y: f32
		if col < kept.cols {
			y = kept.y[col]
		} else {
			f := x_freq(r, (x + 0.5) / s)
			db: f32 = 0
			for c in coefs[:n] do db += dsp.biquad_db(c, FS, f)
			y = clamp(gain_y(r, db) * s, top, bot)
			if !fresh && col < EQ_CURVE_COLS do kept.y[col] = y
		}
		col += 1
		fill_rect(ui.c, {x, min(y, y0), 1, abs(y - y0)}, fill_col)
		// Where the high-pass has the curve below the floor, leave it off rather than draw along the edge.
		if x > p.x && (py < bot - 0.5 || y < bot - 0.5) do stroke_line(ui.c, px, py, x + 0.5, y, 2 * s, th.accent)
		px, py = x + 0.5, y
	}
	if !fresh {
		kept.eq, kept.hp_on, kept.hp_hz, kept.r, kept.s = pr.eq, pr.highpass_on, pr.highpass_hz, r, s
		kept.cols = col
		kept.ok = col <= EQ_CURVE_COLS // a wider graph than that is worked out every frame
	}

	for b, i in pr.eq {
		if b.kind == .Off do continue
		cx, cy := freq_x(r, b.freq_hz) * s, gain_y(r, b.gain_db) * s
		active := i == sel^
		// The selected band is solid; the others are rings.
		fill_circle(ui.c, cx, cy, (NODE_R + 1.5) * s, th.meter_bg)
		fill_circle(ui.c, cx, cy, NODE_R * s, th.accent)
		if !active do fill_circle(ui.c, cx, cy, (NODE_R - 2) * s, th.meter_bg) // a 2 px ring, so it doesn't look disabled
		label(ui, &ui.f.small_strong, cx / s, cy / s, BAND_NUMS[i], active ? th.on_accent : th.text, .Center)
	}
	return
}

// The selected band as four label and value pairs on fixed columns, so nothing jumps while you
// drag. The type is set in the config, so it reads as part of the band's name.
eq_readout :: proc(ui: ^Ui, x, cy: f32, b: dsp.EQ_Band, index: int) {
	th := &ui.th
	num: [24]u8
	field: [32]u8
	pair :: proc(ui: ^Ui, x, cy: f32, name, value: string) {
		label(ui, &ui.f.caption, x, cy, name, ui.th.faint)
		label(ui, &ui.f.caption, x + 40, cy, value, ui.th.text)
	}
	kind := "Off"
	switch b.kind {
	case .Peaking:    kind = "Peak"
	case .Low_Shelf:  kind = "Low shelf"
	case .High_Shelf: kind = "High shelf"
	case .Off:
	}
	pair(ui, x, cy, "Band", BAND_NUMS[index])
	label(ui, &ui.f.caption, x + 52, cy, kind, th.text)

	hz := b.freq_hz
	n := 0
	if hz >= 1000 {
		n += copy(field[n:], num_text(num[:], hz / 1000, math.mod(hz, 1000) != 0 ? 2 : 0))
		n += copy(field[n:], " kHz")
	} else {
		n += copy(field[n:], num_text(num[:], hz, 0))
		n += copy(field[n:], " Hz")
	}
	pair(ui, x + 112, cy, "Freq", string(field[:n]))

	n = 0
	if b.gain_db > 0 do n += copy(field[n:], "+")
	n += copy(field[n:], num_text(num[:], b.gain_db, 1))
	n += copy(field[n:], " dB")
	pair(ui, x + 216, cy, "Gain", string(field[:n]))

	pair(ui, x + 322, cy, b.kind == .Peaking ? "Q" : "Slope", num_text(num[:], b.q, b.kind == .Peaking ? 1 : 2))
}
// Position of f along the graph's log axis, 0..1.
log_pos :: proc "contextless" (f: f32) -> f32 {
	return math.ln(f / EQ_F_MIN) / math.ln(EQ_F_MAX / EQ_F_MIN)
}
