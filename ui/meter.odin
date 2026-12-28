package voz_ui

import "core:math"

import "../dsp"
import vd "veil:draw"
import "veil:input"
import v "veil:ui"

METER_DB_MIN :: f32(-60)
CLIP_WARN_DB :: f32(-3)

@(private) METER_W   :: 160
@(private) METER_TOP :: f32(22)
@(private) METER_BOT :: f32(CONTENT_H - 20)

// The meter columns, left to right: threshold handles, IN, the dB scale shared by IN and OUT,
// OUT, then GR with its own numbers. Each handle sits against the meter it acts on.
@(private) PILL_W   :: f32(68)
@(private) IN_X     :: PILL_W + 5
@(private) BAR_W    :: f32(18)
@(private) SCALE_CX :: IN_X + BAR_W + 12
@(private) OUT_X    :: IN_X + BAR_W + 24
@(private) GR_X     :: OUT_X + BAR_W + 12
@(private) GR_W     :: f32(6)
@(private) GR_DB_MAX :: f32(30) // 10, 20, 30 land on the level scale's −20, −40, −60 rows
@(private) HANDLE_H :: 20

@(private)
Meter_Draw :: struct {
	p:         ^Panel,
	gate_db:   f32,  // IN is dim below it
	gate_mark: bool, // show VOICE
	talking:   bool,
	muted, waiting: bool,
}

// Which handle or row the mouse is on, so each can light the other.
@(private)
link_now :: proc(c: ^v.Context) -> Handle {
	on :: proc(c: ^v.Context, line, row: string) -> bool {
		if c.press.id != 0 do return c.press.id == v.id_root(line)
		return v.mouse_over(c, v.id_root(line)) || v.mouse_over(c, v.id_root(row))
	}
	if on(c, "comp line", COMP_ROW) do return .Comp
	if on(c, "gate line", GATE_ROW) do return .Gate
	return .None
}

// No card: the meter sits on the window, so the controls are the only surfaces.
@(private)
meter :: proc(c: ^v.Context, p: ^Panel, m: ^Panel_Model, res: ^Panel_Result) {
	pr, def := m.params, dsp.params_default()
	b := v.box(c, v.id_root("meter"))
	b.width, b.height = v.dip(METER_W), v.dip(CONTENT_H)
	d := v.frame_new(c, Meter_Draw)
	d^ = {
		p = p,
		gate_db = pr.gate_on && !pr.bypass ? pr.gate_thresh_db : METER_DB_MIN,
		gate_mark = p.vad >= 0 && pr.gate_voice && pr.gate_on,
		talking = p.vad >= pr.gate_voice_thresh,
		muted = m.muted, waiting = !m.muted && panel_out_muted(m),
	}
	b.draw_data, b.draw = d, meter_draw
	if v.within(c, b) {
		link := link_now(c)
		// Gate first so the compressor wins on overlap.
		res.params |= threshold(c, v.id_root("gate line"), "Gate", &pr.gate_thresh_db, def.gate_thresh_db, pr.gate_on && !pr.bypass, link == .Gate)
		res.params |= threshold(c, v.id_root("comp line"), "Comp", &pr.comp_thresh_db, def.comp_thresh_db, pr.comp_on && !pr.bypass, link == .Comp)
	}
}

@(private)
db_y :: proc(db: f32) -> f32 { return METER_TOP + (METER_BOT - METER_TOP) * clamp(db / METER_DB_MIN, 0, 1) }

@(private)
Handle_Draw :: struct { tag: string, db: f32, on: bool, lit: f32 }

@(private)
threshold :: proc(c: ^v.Context, id: v.Id, tag: string, db: ^f32, def: f32, on, lit: bool) -> (changed: bool) {
	b := v.box(c, id, {.Focusable, .Wheel, .Floating})
	b.cursor = .Resize_NS
	b.ring = .Outside
	b.paint.radii = HANDLE_H / 2
	b.width, b.height = v.dip(IN_X + BAR_W + 4), v.dip(HANDLE_H)
	s := v.signal(c, b)
	old := db^
	grid, _ := v.rect_of(c, v.id_root("meter"))
	if s.double_clicked {
		db^ = def
		v.press_cancel(c) // the held press must not drag it away again
	} else if (c.press.id == b.id || s.released) && c.mouse != s.press_at { // a press alone doesn't move it
		y := v.to_dip(c, c.mouse.y - grid.y)
		db^ = clamp(math.round((y - METER_TOP) / (METER_BOT - METER_TOP) * METER_DB_MIN * 2) / 2, METER_DB_MIN, 0)
	}
	steps := s.wheel.y
	for k in ([?]input.Key{.Up, .Right}) do for v.box_key(c, b, {key = k}) do steps += 1
	for k in ([?]input.Key{.Down, .Left}) do for v.box_key(c, b, {key = k}) do steps -= 1
	if steps != 0 do db^ = clamp(db^ + steps * 0.5, METER_DB_MIN, 0)

	b.place.offset = {0, db_y(db^) - HANDLE_H / 2}
	d := v.frame_new(c, Handle_Draw)
	d^ = {tag, db^, on, v.anim(c, id, lit ? 1 : 0)}
	b.draw_data, b.draw = d, handle_draw
	num: [16]u8
	v.box_describe(b, .Progress, tag == "Gate" ? "Gate threshold" : "Compressor threshold", num_text(num[:], db^, 1))
	return db^ != old
}

// Quiet at rest, solid while you hover or drag it, or hover its row.
@(private)
handle_draw :: proc(c: ^v.Context, b: ^v.Box, l: ^vd.List) {
	d := (^Handle_Draw)(b.draw_data)
	p, k := pal(c), c.scale
	y := b.rect.y + b.rect.h / 2
	// From the handle straight across IN, the signal it acts on.
	thick := max(math.round((1 + d.lit) * k), 1)
	x0 := b.rect.x + PILL_W * k
	vd.rect(l, {x0, math.round(y - thick / 2), b.rect.x + (IN_X + BAR_W + 1) * k - x0, thick}, v.color_mix(d.on ? p.sub : p.disabled, p.text, d.lit))
	pill := v.Rect{b.rect.x, b.rect.y, PILL_W * k, b.rect.h}
	if d.lit > 0 do vd.shadow(l, pill, pill.h / 2, 6 * k, {0, 2 * k}, v.color_alpha(p.shadow, f32(p.shadow[3]) / 255 * d.lit))
	dark := c.theme.dark
	vd.box(l, pill, {
		fill = v.color_mix(dark ? p.ctrl_hover : p.card, p.text, d.lit),
		stroke = dark ? {} : v.color_alpha(p.text, 0.2 * (1 - d.lit)), // pale on pale needs an edge
		stroke_width = dark ? 0 : max(1, math.floor(k)),
		radii = pill.h / 2,
	})
	ink := v.color_mix(d.on ? p.text : p.faint, p.on_accent, d.lit)
	put_text(c, l, d.tag, SMALL_STRONG, v.color_alpha(ink, 0.65), pill.x + 8 * k, y)
	num: [16]u8
	put_text(c, l, num_text(num[:], d.db, d.db == math.floor(d.db) ? 0 : 1), SMALL_STRONG, ink, pill.x + pill.w - 8 * k, y, .End)
}

@(private)
meter_draw :: proc(c: ^v.Context, b: ^v.Box, l: ^vd.List) {
	d := (^Meter_Draw)(b.draw_data)
	p, k, m := pal(c), c.scale, d.p
	ox, oy := b.rect.x, b.rect.y
	caption := c.theme.text[.Caption]
	caption.tabular = true

	// Peak readouts over each bar: red once a peak reaches 0 dB.
	peak :: proc(c: ^v.Context, l: ^vd.List, style: v.Text_Style, x, y, db: f32) {
		num: [8]u8
		s := db <= METER_DB_MIN + 0.5 ? "−∞" : num_text(num[:], db, 0) // silence, so the row never empties
		put_text(c, l, s, style, db >= -0.5 ? pal(c).red : pal(c).text, x, y, .Center)
	}
	ny := oy + 6 * k
	peak(c, l, caption, ox + (IN_X + BAR_W / 2) * k, ny, m.peak_db)
	if d.waiting do put_text(c, l, "PTT", caption, p.sub, ox + (OUT_X + BAR_W / 2) * k, ny, .Center) // why it's silent
	else do peak(c, l, caption, ox + (OUT_X + BAR_W / 2) * k, ny, m.out_peak_db)
	num: [8]u8
	put_text(c, l, m.gr_db >= 0.5 ? num_text(num[:], m.gr_db, 0) : "0", caption, p.text, ox + (GR_X + GR_W / 2) * k, ny, .Center) // unsigned, like its scale
	if d.gate_mark do put_text(c, l, "VOICE", SMALL_STRONG, d.talking ? p.green : p.faint, ox + (PILL_W - 6) * k, ny, .End)

	for db := f32(0); db >= METER_DB_MIN; db -= 10 {
		buf: [8]u8
		put_text(c, l, num_text(buf[:], db, 0), SMALL, p.sub, ox + SCALE_CX * k, oy + db_y(db) * k, .Center)
	}
	// Two tones: lit above the gate threshold, dim below it (the gate holds that back).
	level_bar(c, l, ox + IN_X * k, oy, m.in_db, m.peak_db, d.gate_db)
	level_bar(c, l, ox + OUT_X * k, oy, m.out_db, m.out_peak_db, METER_DB_MIN)
	gain_bar(c, l, ox + GR_X * k, oy, m.gr_db)

	ly := oy + (CONTENT_H - 6) * k
	put_text(c, l, "IN", SMALL_STRONG, p.sub, ox + (IN_X + BAR_W / 2) * k, ly, .Center)
	put_text(c, l, "OUT", SMALL_STRONG, d.muted ? p.red : p.sub, ox + (OUT_X + BAR_W / 2) * k, ly, .Center)
	put_text(c, l, "GR", SMALL_STRONG, p.sub, ox + (GR_X + GR_W / 2) * k, ly, .Center)
}

@(private)
level_bar :: proc(c: ^v.Context, l: ^vd.List, x, oy, level_db, peak_db, dim_db: f32) {
	p, k := pal(c), c.scale
	top, bot := oy + METER_TOP * k, oy + METER_BOT * k
	vd.rect(l, {x - 2 * k, top - 2 * k, (BAR_W + 4) * k, bot - top + 4 * k}, p.meter_bg, 4 * k)
	pitch, gap := max(math.round(4 * k), 3), max(math.round(k), 1)
	x0, x1 := math.round(x), math.round(x + BAR_W * k)
	seg_db := -METER_DB_MIN * pitch / (bot - top)
	lit   := v.color_mix(p.meter_bg, p.text, c.theme.dark ? 0.68 : 0.72)
	unlit := v.color_mix(p.meter_bg, p.text, c.theme.dark ? 0.04 : 0.10)
	held  := v.color_mix(p.meter_bg, lit, 0.4)
	show_peak := peak_db > METER_DB_MIN + 0.5
	for y1 := math.round(bot); y1 - pitch + gap >= top - 0.5; y1 -= pitch {
		y0 := y1 - pitch + gap
		db := METER_DB_MIN * ((y0 + y1) * 0.5 - top) / (bot - top)
		col := unlit
		if db <= level_db do col = db >= CLIP_WARN_DB ? p.red : (db < dim_db ? held : lit)
		if show_peak && db <= peak_db && db > peak_db - seg_db do col = db >= CLIP_WARN_DB ? p.red : p.text
		vd.rect(l, {x0, y0, x1 - x0, y1 - y0}, col)
	}
}

@(private)
gain_bar :: proc(c: ^v.Context, l: ^vd.List, x, oy, gr_db: f32) {
	p, k := pal(c), c.scale
	top, bot := oy + METER_TOP * k, oy + METER_BOT * k
	vd.rect(l, {x - k, top - 2 * k, (GR_W + 2) * k, bot - top + 4 * k}, c.theme.dark ? p.meter_bg : v.color_mix(p.meter_bg, p.text, 0.08), 3 * k) // a visible well in light too
	pitch, gap := max(math.round(4 * k), 3), max(math.round(k), 1)
	x0, x1 := math.round(x), math.round(x + GR_W * k)
	depth := top + (bot - top) * clamp(gr_db / GR_DB_MAX, 0, 1) // its own scale: a voice rarely needs more
	for y := math.round(top); y + pitch - gap < depth; y += pitch do vd.rect(l, {x0, y, x1 - x0, pitch - gap}, p.sub)
	for db in ([?]f32{10, 20, 30}) {
		buf: [4]u8
		put_text(c, l, num_text(buf[:], db, 0), SMALL, p.faint, x1 + 3 * k, top + (bot - top) * db / GR_DB_MAX)
	}
}

// One meter reading, dt seconds after the last. Muting drops OUT now instead of over seconds.
meter_read :: proc(p: ^Panel, s: dsp.Chain_Stats, dt: f32, out_muted: bool) {
	meter_advance(p, s, dt)
	if out_muted do p.out_db, p.out_peak_db = METER_DB_MIN, METER_DB_MIN
}

// Fast attack, ~24 dB/s fall, 1 s peak hold.
@(private)
meter_advance :: proc(p: ^Panel, s: dsp.Chain_Stats, dt: f32) {
	to_db :: proc(x: f32) -> f32 { return x > 0.001 ? max(20 * math.log10(x), METER_DB_MIN) : METER_DB_MIN }
	fall := 24 * dt
	in_db := to_db(s.in_peak)
	out_db := to_db(s.out_peak)
	p.in_db = max(in_db, p.in_db - fall)
	p.out_db = max(out_db, p.out_db - fall)
	p.gr_db = max(s.comp_gr_db + s.limiter_gr_db, p.gr_db - 2 * fall) // total: compressor + limiter
	p.vad = s.vad
	if s.ns_suspended do p.ns_suspended = true
	if in_db >= p.peak_db {
		p.peak_db, p.peak_hold = in_db, 1
	} else {
		p.peak_hold -= dt
		if p.peak_hold <= 0 do p.peak_db = max(p.peak_db - fall, METER_DB_MIN)
	}
	if out_db >= p.out_peak_db {
		p.out_peak_db, p.out_hold = out_db, 1
	} else {
		p.out_hold -= dt
		if p.out_hold <= 0 do p.out_peak_db = max(p.out_peak_db - fall, METER_DB_MIN)
	}
}
