package voz_ui

import "core:math"

import "../dsp"
import vd "veil:draw"
import v "veil:ui"

EQ_F_MIN :: f32(20)
EQ_F_MAX :: f32(20_000)
EQ_DB    :: f32(12) // the graph spans ±EQ_DB, the same range the config allows

GRAPH_W :: f32(CARD_W - 2 * CARD_PAD)
GRAPH_H :: f32(CONTENT_H - 4 - 2 * ROW_H - 36)

@(private) PEAK_Q_MIN, PEAK_Q_MAX   :: f32(0.3), f32(8)
@(private) SHELF_S_MIN, SHELF_S_MAX :: f32(0.3), f32(1) // shelf slope above 1 overshoots
@(private) NODE_R        :: 8
@(private) NODE_HIT      :: 2 * NODE_R + 16
@(private) EQ_CURVE_COLS :: 2048

// The curve as last worked out: one gain per physical column, and what it came from.
@(private)
Eq_Curve :: struct {
	cols:  int,
	eq:    [dsp.EQ_BANDS]dsp.EQ_Band,
	hp_on: bool,
	hp_hz: f32,
	db:    [EQ_CURVE_COLS]f32,
}

@(private) Graph_Draw :: struct { pr: dsp.Params, curve: ^Eq_Curve }
@(private) Node_Draw  :: struct { index: int, selected: bool }

@(private, rodata) BAND_NUMS := [dsp.EQ_BANDS]string{"1", "2", "3", "4"}
@(private, rodata) DECADE_LABELS := [3]string{"100 Hz", "1 kHz", "10 kHz"}

@(private)
freq_x :: proc "contextless" (r: v.Rect, f: f32) -> f32 {
	return r.x + r.w * log_pos(f)
}

@(private)
x_freq :: proc "contextless" (r: v.Rect, x: f32) -> f32 {
	return EQ_F_MIN * math.exp(clamp((x - r.x) / r.w, 0, 1) * math.ln(EQ_F_MAX / EQ_F_MIN))
}

@(private)
gain_y :: proc "contextless" (r: v.Rect, db: f32) -> f32 {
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
@(private)
eq_graph :: proc(c: ^v.Context, pr: ^dsp.Params, sel: ^int) -> (changed: bool) {
	b := v.box(c, v.id_root("eq graph"), {.Clip})
	b.width, b.height = v.dip(GRAPH_W), v.dip(GRAPH_H)
	b.paint = {fill = pal(c).meter_bg, radii = 5}
	if v.within(c, b) {
		place := v.Rect{0, 0, GRAPH_W, GRAPH_H}
		at, _ := v.rect_of(c, b.id)
		for &band, i in pr.eq {
			if band.kind == .Off do continue
			n := v.box(c, v.id_root("eq point", i), {.Focusable, .Wheel, .Floating})
			n.width, n.height = v.dip(NODE_HIT), v.dip(NODE_HIT)
			n.paint.radii = NODE_HIT / 2
			n.ring = .Inside
			s := v.signal(c, n)
			held := c.press.id == n.id
			if held || s.focus_gained || c.press.id == 0 && s.hovered do sel^ = i
			old := band
			if s.double_clicked {
				band = dsp.params_default().eq[i]
				v.press_cancel(c) // the held press must not drag it away again
			} else if (held || s.released) && c.mouse != s.press_at && at.h > 0 {
				band.freq_hz = round_freq(x_freq(at, c.mouse.x))
				band.gain_db = clamp(math.round((0.5 - (c.mouse.y - at.y) / at.h) * 2 * EQ_DB * 2) / 2, -EQ_DB, EQ_DB)
			}
			if s.wheel.y != 0 {
				if band.kind == .Peaking {
					band.q = clamp(math.round(band.q * math.pow(f32(1.15), s.wheel.y) * 10) / 10, PEAK_Q_MIN, PEAK_Q_MAX)
				} else {
					band.q = clamp(math.round((band.q + s.wheel.y * 0.05) * 100) / 100, SHELF_S_MIN, SHELF_S_MAX)
				}
			}
			for v.box_key(c, n, {key = .Up}) do band.gain_db = min(band.gain_db + 0.5, EQ_DB)
			for v.box_key(c, n, {key = .Down}) do band.gain_db = max(band.gain_db - 0.5, -EQ_DB)
			for v.box_key(c, n, {key = .Right}) do band.freq_hz = clamp(round_freq(band.freq_hz * 1.06), EQ_F_MIN, EQ_F_MAX)
			for v.box_key(c, n, {key = .Left}) do band.freq_hz = clamp(round_freq(band.freq_hz / 1.06), EQ_F_MIN, EQ_F_MAX)
			changed |= band != old

			n.place.offset = {freq_x(place, band.freq_hz) - NODE_HIT / 2, gain_y(place, band.gain_db) - NODE_HIT / 2}
			v.box_describe(n, .Progress, "EQ band", BAND_NUMS[i])
			d := v.frame_new(c, Node_Draw)
			d.index = i
			n.draw_data, n.draw = d, node_draw
		}
		for n := b.first; n != nil; n = n.next {
			d := (^Node_Draw)(n.draw_data)
			d.selected = d.index == sel^
		}

		d := v.frame_new(c, Graph_Draw)
		d^ = {pr^, v.data(c, b.id, Eq_Curve)}
		b.draw_data, b.draw = d, graph_draw
	}
	return
}

// The selected band is solid; the others are rings, so they don't look disabled.
@(private)
node_draw :: proc(c: ^v.Context, b: ^v.Box, l: ^vd.List) {
	d := (^Node_Draw)(b.draw_data)
	p, k := pal(c), c.scale
	x, y := b.rect.x + b.rect.w / 2, b.rect.y + b.rect.h / 2
	circle(l, x, y, (NODE_R + 1.5) * k, p.meter_bg)
	circle(l, x, y, NODE_R * k, p.accent)
	if !d.selected do circle(l, x, y, (NODE_R - 2) * k, p.meter_bg)
	put_text(c, l, BAND_NUMS[d.index], SMALL_STRONG, d.selected ? p.on_accent : p.text, x, y, .Center)
}

@(private)
graph_draw :: proc(c: ^v.Context, b: ^v.Box, l: ^vd.List) {
	d := (^Graph_Draw)(b.draw_data)
	p, k, r := pal(c), c.scale, b.rect
	dark := c.theme.dark
	vd.push_clip(l, r, 5 * k)
	defer vd.pop_clip(l)
	grid  := v.color_mix(p.meter_bg, p.text, dark ? 0.035 : 0.05)
	major := v.color_mix(p.meter_bg, p.text, dark ? 0.10 : 0.13)
	for f in ([?]f32{50, 200, 500, 2000, 5000}) do vd.rect(l, {math.round(freq_x(r, f)), r.y, 1, r.h}, grid)
	for f, i in ([?]f32{100, 1000, 10_000}) {
		x := math.round(freq_x(r, f))
		vd.rect(l, {x, r.y, 1, r.h}, major)
		put_text(c, l, DECADE_LABELS[i], SMALL, p.sub, x + 4 * k, r.y + r.h - 9 * k)
	}
	for db in ([?]f32{-6, 6}) do vd.rect(l, {r.x, math.round(gain_y(r, db)), r.w, 1}, grid)
	y0 := math.round(gain_y(r, 0))
	vd.rect(l, {r.x, y0, r.w, max(math.round(1.5 * k), 1)}, major) // the cut/boost line, heavier than the grid
	// Every label just above its line; +12 and −12 sit on the edges.
	lx := r.x + 8 * k
	put_text(c, l, "+12 dB", SMALL, p.sub, lx, r.y + 10 * k)
	put_text(c, l, "+6", SMALL, p.sub, lx, gain_y(r, 6) - 8 * k)
	put_text(c, l, "0", SMALL, p.sub, lx, y0 - 8 * k)
	put_text(c, l, "−6", SMALL, p.sub, lx, gain_y(r, -6) - 8 * k)
	put_text(c, l, "−12", SMALL, p.sub, lx, r.y + r.h - 10 * k)

	cols := min(int(r.w), EQ_CURVE_COLS)
	if cols <= 0 do return
	curve_update(d.curve, &d.pr, cols)
	// One column of pixels at a time: a fill toward 0 dB, then the line, as tall as it is steep.
	top, bot := r.y + 2 * k, r.y + r.h - 2 * k
	fill := v.color_alpha(p.accent, dark ? 0.08 : 0.07)
	py := clamp(gain_y(r, d.curve.db[0]), top, bot)
	for i in 0 ..< cols {
		x := r.x + f32(i)
		y := clamp(gain_y(r, d.curve.db[i]), top, bot)
		edge := clamp(gain_y(r, d.curve.db[i]), r.y, r.y + r.h)
		if abs(edge - y0) > 0.5 do vd.rect(l, {x, min(edge, y0), 1, abs(edge - y0)}, fill)
		// Where the high-pass has the curve below the floor, leave it off rather than draw along the edge.
		if py < bot - 0.5 || y < bot - 0.5 {
			tall := 2 * k * math.sqrt(1 + (y - py) * (y - py)) // the same width across the line at any slope
			vd.rect(l, {x, (y + py - tall) / 2, 1, tall}, p.accent)
		}
		py = y
	}
}

// The gains only change with the bands, the high-pass or the width, and each one costs a sin and a
// log per band, so they are kept between frames.
@(private)
curve_update :: proc(k: ^Eq_Curve, pr: ^dsp.Params, cols: int) {
	if k.cols == cols && k.eq == pr.eq && k.hp_on == pr.highpass_on && k.hp_hz == pr.highpass_hz do return
	k.cols, k.eq, k.hp_on, k.hp_hz = cols, pr.eq, pr.highpass_on, pr.highpass_hz
	FS :: f32(dsp.SAMPLE_RATE)
	coefs: [dsp.EQ_BANDS + 1]dsp.Biquad_Coefs
	n := 0
	for b in pr.eq do if co, on := dsp.band_coefs(FS, b); on { coefs[n] = co; n += 1 }
	if pr.highpass_on { coefs[n] = dsp.coefs_highpass(FS, pr.highpass_hz, 0.7071); n += 1 }
	for i in 0 ..< cols {
		f := x_freq({0, 0, f32(cols), 1}, f32(i) + 0.5)
		k.db[i] = 0
		for co in coefs[:n] do k.db[i] += dsp.biquad_db(co, FS, f)
	}
}

// The selected band as label and value pairs on fixed columns, so nothing jumps while you drag.
// The type is set in the config, so it reads as part of the band's name.
@(private)
eq_readout :: proc(c: ^v.Context, b: dsp.EQ_Band, index: int) {
	style := c.theme.text[.Caption]
	style.tabular = true
	if v.row(c, {width = v.fill(), height = v.dip(ROW_H), pad = v.pad_xy(CARD_PAD, 0), align = .Center}) {
		rule(c)
		pair :: proc(c: ^v.Context, style: v.Text_Style, name, value: string, width, label: f32) {
			text(c, name, style, pal(c).faint, v.dip(label))
			text(c, value, style, pal(c).text, v.dip(width - label))
		}
		kind := "Off"
		switch b.kind {
		case .Peaking:    kind = "Peak"
		case .Low_Shelf:  kind = "Low shelf"
		case .High_Shelf: kind = "High shelf"
		case .Off:
		}
		pair(c, style, "Band", BAND_NUMS[index], 48, 34)
		text(c, kind, style, pal(c).text, v.dip(76))

		num: [24]u8
		field: [32]u8
		khz := b.freq_hz >= 1000
		n := copy(field[:], num_text(num[:], khz ? b.freq_hz / 1000 : b.freq_hz, khz && math.mod(b.freq_hz, 1000) != 0 ? 2 : 0))
		n += copy(field[n:], khz ? " kHz" : " Hz")
		pair(c, style, "Freq", string(field[:n]), 104, 32)

		n = b.gain_db > 0 ? copy(field[:], "+") : 0
		n += copy(field[n:], num_text(num[:], b.gain_db, 1))
		n += copy(field[n:], " dB")
		pair(c, style, "Gain", string(field[:n]), 104, 34)
		pair(c, style, b.kind == .Peaking ? "Q" : "Slope", num_text(num[:], b.q, b.kind == .Peaking ? 1 : 2), 72, b.kind == .Peaking ? 18 : 38)
	}
}

// Position of f along the graph's log axis, 0..1.
log_pos :: proc "contextless" (f: f32) -> f32 {
	return math.ln(f / EQ_F_MIN) / math.ln(EQ_F_MAX / EQ_F_MIN)
}
