package voz_ui

import "core:math"

import vd "veil:draw"
import "veil:input"
import txt "veil:text"
import v "veil:ui"

// The pieces veil doesn't have: a slider, voz's cards and rows, and text drawn at a point.

@(private) CARD_PAD    :: 16
@(private) ROW_H       :: 40
@(private) NAME_W      :: 132 // every row shares one grid: name, slider, value, switch
@(private) VALUE_W     :: 60
@(private) SWITCH_W    :: 34

@(private)
text :: proc(c: ^v.Context, s: string, style: v.Text_Style, color: Color, width := v.Size{}, align := txt.Align.Start) -> ^v.Box {
	return v.text(c, s, style, color, {trim = .Ellipsis, align = align}, width)
}

// Text centered on cy inside a draw callback; x is its left, center or right by align. Pixels.
@(private)
put_text :: proc(c: ^v.Context, l: ^vd.List, s: string, style: v.Text_Style, color: Color, x, cy: f32, align := txt.Align.Start) {
	if c.text == nil || len(s) == 0 do return // tests run without fonts
	layout := txt.layout(c.text, s, {
		style = {family = style.family, weight = style.weight, size_dip = style.size, italic = style.italic, tabular = style.tabular},
		scale = c.scale, line_height = v.px(c, style.line_height),
	})
	at := v.Vec2{x, math.round(cy - layout.size.y / 2)}
	switch align {
	case .Start:
	case .Center: at.x -= layout.size.x / 2
	case .End:    at.x -= layout.size.x
	}
	at.x = math.round(at.x)
	colors := [1]Color{color}
	v.draw_text(c, l, layout, at, colors[:])
}

@(private)
circle :: proc(l: ^vd.List, x, y, r: f32, color: Color) {
	vd.rect(l, {x - r, y - r, 2 * r, 2 * r}, color, r)
}

@(private, deferred_in = card_end, require_results)
card :: proc(c: ^v.Context, height: v.Size) -> bool {
	b := v.stack_box(c, 0, .Column, {width = v.fill(), height = height})
	b.paint = {fill = c.theme.colors.pane, stroke = c.theme.colors.pane_border, stroke_width = 1, radii = 6}
	v.block_push(c, b)
	return true
}

@(private)
card_end :: proc(c: ^v.Context, _: v.Size) {
	v.block_end(c)
}

// A card's title, with an optional note at the right.
@(private)
card_head :: proc(c: ^v.Context, title: string, height: f32, note := "", note_ink := Color{}, on := true) {
	if v.row(c, {width = v.fill(), height = v.dip(height), pad = {CARD_PAD, 4, CARD_PAD, 0}, gap = 12, align = .Center}) {
		text(c, title, c.theme.text[.Strong], on ? pal(c).text : pal(c).faint)
		text(c, note, c.theme.text[.Caption], note_ink, v.fill(), .End)
	}
}

// A hairline across the top of the enclosing row, inset like the text.
@(private)
rule :: proc(c: ^v.Context) {
	b := v.box(c)
	b.flags += {.Floating}
	b.place.offset = {CARD_PAD, 0}
	b.width, b.height = v.dip(CARD_W - 2 * CARD_PAD), v.hairline(c)
	b.paint.fill = c.theme.colors.divider
}

Slider :: struct {
	lo, hi, step: f32,
	mul:          f32,    // shown = value * mul; 0 means 1
	unit:         string,
	def:          Maybe(f32), // double-click goes back to this
	off:          bool,
	quiet:        bool,   // drawn subdued but still live (bypassed)
	note:         string, // in place of the value
}

@(private)
Slider_Draw :: struct { t, zero, hot: f32, s: Slider }

@(private) THUMB :: 8

// Drag, scroll, or focus it and use the arrow keys. Returns true when value changed.
slider :: proc(c: ^v.Context, id: v.Id, name: string, value: ^f32, s: Slider) -> (changed: bool) {
	b := v.box(c, id, {.Focusable, .Wheel})
	b.width, b.height = v.fill(), v.dip(24)
	b.disabled ||= s.off
	b.ring = .Outside
	b.paint.radii = 6
	sig := v.signal(c, b)
	old := value^

	if !b.disabled {
		held := c.press.id == b.id
		if def, has := s.def.?; has && sig.double_clicked {
			value^ = def
			v.press_cancel(c) // the held press must not drag it away again
		} else if held || sig.pressed || sig.released {
			pad := v.px(c, THUMB)
			t := clamp((c.mouse.x - sig.rect.x - pad) / max(sig.rect.w - 2 * pad, 1), 0, 1)
			value^ = snapped(s, s.lo + t * (s.hi - s.lo))
		}
		if sig.wheel.y != 0 do value^ = clamp(value^ + sig.wheel.y * s.step, s.lo, s.hi)
		steps: f32
		for k in ([?]input.Key{.Right, .Up}) do for v.box_key(c, b, {key = k}) do steps += 1
		for k in ([?]input.Key{.Left, .Down}) do for v.box_key(c, b, {key = k}) do steps -= 1
		for v.box_key(c, b, {key = .Page_Up}) do steps += 10
		for v.box_key(c, b, {key = .Page_Down}) do steps -= 10
		if steps != 0 do value^ = snapped(s, value^ + steps * s.step)
		if v.box_key(c, b, {key = .Home}) do value^ = s.lo
		if v.box_key(c, b, {key = .End}) do value^ = s.hi
	}
	changed = value^ != old

	d := v.frame_new(c, Slider_Draw)
	d^ = {t = clamp((value^ - s.lo) / (s.hi - s.lo), 0, 1), zero = s.lo == -s.hi ? 0.5 : 0, hot = sig.hot_t, s = s}
	b.draw_data, b.draw = d, slider_draw
	buf: [40]u8
	v.box_describe(b, .Progress, name, slider_text(s, value^, buf[:]))
	return
}

@(private)
snapped :: proc(s: Slider, x: f32) -> f32 {
	return clamp(s.lo + math.round((x - s.lo) / s.step) * s.step, s.lo, s.hi)
}

@(private)
slider_text :: proc(s: Slider, value: f32, buf: []u8) -> string {
	mul := s.mul == 0 ? 1 : s.mul
	num: [32]u8
	n := copy(buf, num_text(num[:], value * mul, s.step * mul < 1 ? 1 : 0))
	n += copy(buf[n:], s.unit)
	return string(buf[:n])
}

@(private)
slider_draw :: proc(c: ^v.Context, b: ^v.Box, l: ^vd.List) {
	d := (^Slider_Draw)(b.draw_data)
	p := pal(c)
	k := c.scale
	live := !b.disabled && !d.s.quiet
	x0, x1 := b.rect.x + THUMB * k, b.rect.x + b.rect.w - THUMB * k
	cy := b.rect.y + b.rect.h / 2
	x := x0 + (x1 - x0) * d.t
	fill := live ? v.color_mix(p.accent, p.accent_hover, d.hot) : p.disabled
	bar := v.Rect{x0 - 2 * k, cy - 2 * k, x1 - x0 + 4 * k, 4 * k}
	vd.rect(l, bar, p.track, 2 * k)
	if d.zero > 0 {
		// Gain: filled out from 0 dB, with a tick there, so 0 reads as nothing applied.
		zx := x0 + (x1 - x0) * d.zero
		vd.rect(l, vd.rect_snap({zx - k, cy - 6 * k, 2 * k, 12 * k}), p.sub)
		vd.rect(l, {min(zx, x), bar.y, abs(x - zx), bar.h}, fill, 2 * k)
	} else {
		vd.rect(l, {bar.x, bar.y, x - x0 + 2 * k, bar.h}, fill, 2 * k)
	}
	r := (THUMB + d.hot) * k
	thumb := v.Rect{x - r, cy - r, 2 * r, 2 * r}
	if !b.disabled do vd.shadow(l, thumb, r, 3 * k, {0, k}, p.shadow)
	if !c.theme.dark do circle(l, x, cy, r + k, b.disabled ? p.track : v.color_mix(p.card, p.text, 0.3)) // a rim, or white on white vanishes
	circle(l, x, cy, r, live ? p.knob : v.color_mix(p.knob, p.card, c.theme.dark ? 0.6 : 0.2)) // dimmed, never gone
}

Row :: struct {
	name:   string,
	about:  string,     // a line under it
	on:     ^bool,      // the switch, if it has one
	value:  ^f32,       // the slider, if it has one
	slider: Slider,
	off:    bool,       // the whole row is unavailable
	dim_switch: bool,   // still a switch, but what it turns on is paused
	quiet:  bool,
	lit:    bool,
	line:   bool,       // a rule above
}

Row_Out :: struct { switched, slid: bool }

// One settings row: name, slider and value, switch. Columns without a control stay empty, so the
// values line up down the card.
@(private)
setting :: proc(c: ^v.Context, id: v.Id, height: f32, r: Row) -> (out: Row_Out) {
	p := pal(c)
	b := v.stack_box(c, id, .Column, {flags = {.Block}, width = v.fill(), height = v.dip(height), justify = .Center})
	if v.within(c, b) {
		if r.line do rule(c)
		if r.lit {
			glow := v.box(c)
			glow.flags += {.Floating}
			glow.place.offset = {10, 3}
			glow.width, glow.height = v.dip(CARD_W - 20), v.dip(height - 6)
			glow.paint = {fill = v.color_mix(p.card, p.ctrl_hover, 0.6), radii = 5}
		}
		if v.row(c, {width = v.fill(), height = v.dip(r.about != "" ? 24 : 32), pad = v.pad_xy(CARD_PAD, 0), align = .Center}) {
			ink := r.off ? p.disabled : (r.quiet ? p.sub : p.text)
			text(c, r.name, c.theme.text[.Body], ink, r.value != nil ? v.dip(NAME_W) : v.fill())
			if r.value != nil {
				s := r.slider
				s.off ||= r.off || (r.on != nil && !r.on^)
				s.quiet ||= r.quiet
				out.slid = slider(c, v.id(c, "slider"), r.name, r.value, s)
				buf: [40]u8
				shown, ink := slider_text(s, r.value^, buf[:]), s.off || s.quiet ? p.disabled : p.sub
				if s.note != "" do shown, ink = s.note, p.amber
				style := c.theme.text[.Body]
				style.tabular = true
				text(c, shown, style, ink, v.dip(VALUE_W), .End)
				v.spacer(c, v.dip(16))
			}
			if r.on != nil {
				// Still a live switch, drawn dimmer: the block is skipped, you didn't turn it off.
				if v.row(c, {width = v.dip(SWITCH_W), align = .Center}) {
					hold := v.parent_box(c)
					if r.on^ && (r.quiet || r.dim_switch) do hold.opacity = 0.5
					out.switched = v.toggle(c, r.on, r.name, r.off, id = "switch")
				}
			} else {
				v.spacer(c, v.dip(SWITCH_W))
			}
		}
		if r.about != "" {
			if v.row(c, {width = v.fill(), pad = v.pad_xy(CARD_PAD, 0)}) {
				text(c, r.about, c.theme.text[.Caption], r.off ? p.disabled : p.sub, v.fill())
			}
		}
	}
	return
}
