package ui

import "core:math"

import "../config"

Theme :: struct {
	dark:        bool,
	bg:          Color,
	card:        Color,
	card_line:   Color,
	ctrl:        Color,
	ctrl_hover:  Color,
	ctrl_press:  Color,
	popup:       Color,
	popup_line:  Color,
	text:        Color,
	sub:         Color, // secondary text
	faint:       Color, // tertiary text, ticks
	disabled:    Color,
	accent:      Color,
	accent_hover: Color,
	on_accent:   Color,
	knob:        Color,
	track:       Color,
	meter_bg:    Color,
	green:       Color,
	red:         Color,
	amber:       Color,
	close_hover: Color,
	shadow:      Color,
}

theme_make :: proc "contextless" (dark: bool) -> Theme {
	if dark {
		return {
			dark = true,
			bg = rgb(14, 15, 18), card = rgb(23, 25, 29), card_line = rgb(31, 34, 39),
			ctrl = rgb(35, 38, 44), ctrl_hover = rgb(43, 47, 54), ctrl_press = rgb(30, 33, 38),
			popup = rgb(52, 55, 64), popup_line = rgb(108, 113, 124),
			text = rgb(237, 238, 240), sub = rgb(160, 165, 174), faint = rgb(107, 112, 122), disabled = rgb(100, 104, 113),
			accent = rgb(228, 229, 226), accent_hover = rgb(250, 250, 248), on_accent = rgb(17, 18, 21),
			knob = rgb(242, 242, 245), track = rgb(58, 62, 71),
			meter_bg = rgb(11, 12, 14),
			green = rgb(91, 228, 155), red = rgb(239, 68, 68), amber = rgb(255, 181, 71),
			close_hover = rgb(229, 56, 76),
			shadow = Color(0x80000000),
		}
	}
	return {
		dark = false,
		bg = rgb(240, 240, 243), card = rgb(255, 255, 255), card_line = rgb(228, 229, 234),
		ctrl = rgb(238, 239, 242), ctrl_hover = rgb(229, 230, 235), ctrl_press = rgb(221, 222, 228),
		popup = rgb(255, 255, 255), popup_line = rgb(225, 227, 232),
		text = rgb(22, 23, 26), sub = rgb(92, 97, 107), faint = rgb(142, 147, 156), disabled = rgb(160, 164, 172),
		accent = rgb(46, 47, 52), accent_hover = rgb(70, 72, 78), on_accent = rgb(255, 255, 255),
		knob = rgb(255, 255, 255), track = rgb(222, 224, 229),
		meter_bg = rgb(236, 237, 240),
		green = rgb(24, 168, 102), red = rgb(220, 38, 38), amber = rgb(166, 102, 0), // dark enough to read as text on white
		close_hover = rgb(229, 56, 76),
		shadow = Color(0x28000000),
	}
}

Fonts :: struct {
	body:   Font, // 14
	strong: Font, // 14 semibold
	caption: Font, // 12
	small:  Font,
	small_strong: Font,
	title:  Font,
}

Cursor :: enum u8 { Arrow, Resize_NS }

Ui :: struct {
	c:     ^Canvas,
	gc:    ^Glyph_Cache,
	f:     ^Fonts,
	th:    Theme,
	s:     f32, // DPI scale

	// Input for this frame, logical units. mx/my < 0 when the mouse is outside.
	mx, my:   f32,
	down:     bool, // left button held
	pressed:  bool, // went down this frame
	released: bool, // went up this frame
	wheel:    f32,  // notches, + = up
	double:   bool, // this press is the second of a double-click
	key:      config.Key,         // went down this frame (only sent while capturing a shortcut)
	mods:     config.Hotkey_Mods, // held now

	active:   u32,  // widget holding the mouse
	blocked:  bool, // a popup owns input; base widgets don't react
	quiet:    bool, // draw controls subdued (bypassed) while they still respond
	cursor:   Cursor,

	eq_curve: Eq_Curve, // the EQ graph's curve, kept between frames
}

// Logical to physical.
S :: #force_inline proc "contextless" (ui: ^Ui, r: Rect) -> Rect {
	return {r.x * ui.s, r.y * ui.s, r.w * ui.s, r.h * ui.s}
}

ui_begin :: proc "contextless" (ui: ^Ui) {
	ui.cursor = .Arrow
}

ui_end :: proc "contextless" (ui: ^Ui) {
	if ui.released || !ui.down do ui.active = 0
	ui.pressed, ui.released, ui.wheel, ui.key, ui.double = false, false, 0, .None, false
}

Interaction :: struct { hover, held, clicked: bool }

interact :: proc "contextless" (ui: ^Ui, id: u32, r: Rect) -> (it: Interaction) {
	inside := !ui.blocked && rect_contains(r, ui.mx, ui.my)
	it.hover = inside && (ui.active == 0 || ui.active == id)
	if it.hover && ui.pressed do ui.active = id
	it.held = ui.active == id && ui.down
	it.clicked = ui.active == id && ui.released && inside
	return
}

CARD_RADIUS :: 6
CTRL_RADIUS :: 4

card :: proc(ui: ^Ui, r: Rect) {
	p := S(ui, r)
	fill_rrect(ui.c, p, CARD_RADIUS * ui.s, ui.th.card)
	stroke_rrect(ui.c, p, CARD_RADIUS * ui.s, max(1, ui.s), ui.th.card_line)
}

label :: proc(ui: ^Ui, f: ^Font, x, cy: f32, s: string, col: Color, align := Align.Left, max_w: f32 = 0) {
	draw_label(ui.c, ui.gc, f, x * ui.s, cy * ui.s, s, col, align, max_w * ui.s)
}

// Horizontal slider across r (thumb travels inside r). Returns true when *v changed.
slider :: proc(ui: ^Ui, id: u32, r: Rect, v: ^f32, lo, hi, step: f32, enabled := true) -> bool {
	th := &ui.th
	it: Interaction
	if enabled do it = interact(ui, id, r)
	THUMB :: 8
	x0, x1 := r.x + THUMB, r.x + r.w - THUMB
	cy := r.y + r.h * 0.5

	changed := false
	if it.held {
		t := clamp((ui.mx - x0) / (x1 - x0), 0, 1)
		nv := lo + math.round(t * (hi - lo) / step) * step
		if nv != v^ { v^ = nv; changed = true }
	} else if it.hover && ui.wheel != 0 {
		nv := clamp(v^ + ui.wheel * step, lo, hi)
		if nv != v^ { v^ = nv; changed = true }
	}

	t := clamp((v^ - lo) / (hi - lo), 0, 1)
	tx := x0 + (x1 - x0) * t
	fill := enabled && !ui.quiet ? (it.hover || it.held ? th.accent_hover : th.accent) : th.disabled
	fill_rrect(ui.c, S(ui, {x0 - 2, cy - 2, x1 - x0 + 4, 4}), 2 * ui.s, th.track)
	if lo == -hi {
		// Gain: filled out from 0 dB, with a tick there, so 0 reads as nothing applied.
		zx := x0 + (x1 - x0) * (-lo / (hi - lo))
		fill_rect(ui.c, S(ui, {zx - 1, cy - 6, 2, 12}), th.sub)
		fill_rrect(ui.c, S(ui, {min(zx, tx), cy - 2, abs(tx - zx), 4}), 2 * ui.s, fill)
	} else {
		fill_rrect(ui.c, S(ui, {x0 - 2, cy - 2, tx - x0 + 2, 4}), 2 * ui.s, fill)
	}

	rad: f32 = it.held || it.hover ? THUMB + 1 : THUMB
	if enabled do fill_shadow(ui.c, S(ui, {tx - rad, cy - rad + 1, 2 * rad, 2 * rad}), rad * ui.s, 3 * ui.s, th.shadow)
	if !th.dark do fill_circle(ui.c, tx * ui.s, cy * ui.s, (rad + 1) * ui.s, enabled ? mix(th.card, th.text, 0.3) : th.track) // a rim, or white on white vanishes
	fill_circle(ui.c, tx * ui.s, cy * ui.s, rad * ui.s, enabled && !ui.quiet ? th.knob : mix(th.knob, th.card, th.dark ? 0.6 : 0.2)) // dimmed, never gone
	return changed
}

toggle :: proc(ui: ^Ui, id: u32, x, cy: f32, v: ^bool, dim := false) -> bool {
	th := &ui.th
	TW, TH :: 32, 18
	it := interact(ui, id, {x, cy - 16, TW, 32})
	if it.clicked do v^ = !v^

	pill := S(ui, {x, cy - TH / 2, TW, TH})
	knob: f32 = it.held ? 5.5 : 6
	if v^ {
		on := dim || ui.quiet ? mix(th.card, th.accent, 0.45) : (it.hover ? th.accent_hover : th.accent) // dim: still clickable, but the block is skipped
		fill_rrect(ui.c, pill, TH / 2 * ui.s, on)
		fill_circle(ui.c, (x + TW - 9) * ui.s, cy * ui.s, knob * ui.s, th.on_accent)
	} else {
		fill_rrect(ui.c, pill, TH / 2 * ui.s, th.dark ? (it.hover ? rgb(62, 66, 74) : rgb(52, 55, 62)) : (it.hover ? th.ctrl_hover : th.ctrl))
		stroke_rrect(ui.c, pill, TH / 2 * ui.s, max(1, ui.s), th.dark ? th.sub : th.faint)
		fill_circle(ui.c, (x + 9) * ui.s, cy * ui.s, (knob - 1) * ui.s, th.sub)
	}
	return it.clicked
}

dropdown :: proc(ui: ^Ui, id: u32, r: Rect, text: string) -> bool {
	th := &ui.th
	it := interact(ui, id, r)
	p := S(ui, r)
	fill_rrect(ui.c, p, CTRL_RADIUS * ui.s, it.held ? th.ctrl_press : (it.hover ? th.ctrl_hover : th.ctrl))
	label(ui, &ui.f.body, r.x + 12, r.y + r.h * 0.5, text, th.text, .Left, r.w - 44)
	chevron_down(ui.c, (r.x + r.w - 18) * ui.s, (r.y + r.h * 0.5) * ui.s, 4 * ui.s, 1.4 * ui.s, th.sub)
	return it.clicked
}

back_header :: proc(ui: ^Ui, id: u32, x, cy: f32, title: string) -> bool {
	th := &ui.th
	// The title is part of the button, so the target isn't just the chevron.
	hit := Rect{x, cy - 16, 40 + text_width(ui.gc, &ui.f.title, title) / ui.s + 12, 32}
	it := interact(ui, id, hit)
	if it.hover do fill_rrect(ui.c, S(ui, hit), CTRL_RADIUS * ui.s, th.ctrl_hover)
	chevron_left(ui.c, (x + 16) * ui.s, cy * ui.s, 5 * ui.s, 1.6 * ui.s, th.text)
	label(ui, &ui.f.title, x + 40, cy, title, th.text)
	return it.clicked
}

Caption_Button :: enum u8 { Minimize, Close }

caption_button :: proc(ui: ^Ui, id: u32, r: Rect, kind: Caption_Button) -> bool {
	th := &ui.th
	it := interact(ui, id, r)
	ink := th.sub
	if it.hover {
		bg := kind == .Close ? th.close_hover : th.ctrl_hover
		if it.held do bg = mix(bg, th.bg, 0.25)
		fill_rrect(ui.c, S(ui, rect_inset(r, 4)), CTRL_RADIUS * ui.s, bg)
		ink = kind == .Close ? rgb(255, 255, 255) : th.text
	}
	cx, cy := (r.x + r.w * 0.5) * ui.s, (r.y + r.h * 0.5) * ui.s
	k, w := 4.5 * ui.s, 1.3 * ui.s
	switch kind {
	case .Minimize:
		stroke_line(ui.c, cx - k, cy, cx + k, cy, w, ink)
	case .Close:
		stroke_line(ui.c, cx - k, cy - k, cx + k, cy + k, w, ink)
		stroke_line(ui.c, cx - k, cy + k, cx + k, cy - k, w, ink)
	}
	return it.clicked
}

// Dropdown list popup anchored under `anchor`. Call after all base widgets, with
// ui.blocked set during the base pass. Returns (picked index or -1, close).
list_popup :: proc(ui: ^Ui, id: u32, anchor: Rect, items: []string, sel: int, scroll: ^int, bottom: f32, show: proc "contextless" (string) -> string = nil) -> (picked: int, close: bool) {
	th := &ui.th
	picked = -1
	ITEM :: 32
	PAD :: 4
	visible := clamp(int((bottom - (anchor.y + anchor.h + 4) - 2 * PAD) / ITEM), 1, len(items))
	scroll^ = clamp(scroll^, 0, len(items) - visible)
	r := Rect{anchor.x, anchor.y + anchor.h + 6, anchor.w, f32(visible) * ITEM + 2 * PAD}

	was_blocked := ui.blocked
	ui.blocked = false
	defer ui.blocked = was_blocked

	if rect_contains(r, ui.mx, ui.my) && ui.wheel != 0 {
		scroll^ = clamp(scroll^ - int(ui.wheel), 0, len(items) - visible)
	}
	if ui.pressed && !rect_contains(r, ui.mx, ui.my) {
		close = true
		ui.pressed = false // swallow: the click only dismisses
	}

	p := S(ui, r)
	// Dim what's behind, so the list sits above the page and nothing half-shows under its edge.
	fill_rect(ui.c, S(ui, {0, 0, PANEL_W, PANEL_H}), th.dark ? Color(0x73000000) : Color(0x1F000000))
	stroke_rrect(ui.c, S(ui, anchor), CTRL_RADIUS * ui.s, max(1, ui.s), mix(th.popup, th.text, 0.45)) // the field it came from
	fill_shadow(ui.c, {p.x, p.y + 6 * ui.s, p.w, p.h}, 6 * ui.s, 20 * ui.s, th.dark ? Color(0xD0000000) : th.shadow)
	fill_rrect(ui.c, p, 6 * ui.s, th.popup)
	stroke_rrect(ui.c, p, 6 * ui.s, max(1, ui.s), th.popup_line)

	for i in 0 ..< visible {
		idx := scroll^ + i
		ir := Rect{r.x + PAD, r.y + PAD + f32(i) * ITEM, r.w - 2 * PAD, ITEM}
		it := interact(ui, id + u32(idx) + 1, ir)
		if it.hover {
			tint: f32 = it.held ? 0.08 : 0.11
			fill_rrect(ui.c, S(ui, rect_inset(ir, 1)), 3 * ui.s, mix(th.popup, th.text, tint))
		}
		label(ui, &ui.f.body, ir.x + 10, ir.y + ITEM * 0.5, show != nil ? show(items[idx]) : items[idx], th.text, .Left, ir.w - 40)
		if idx == sel {
			cx, cy, k := (ir.x + ir.w - 18) * ui.s, (ir.y + ITEM * 0.5) * ui.s, 4 * ui.s
			stroke_line(ui.c, cx - k, cy, cx - k * 0.35, cy + k * 0.65, 1.5 * ui.s, th.text)
			stroke_line(ui.c, cx - k * 0.35, cy + k * 0.65, cx + k, cy - k * 0.7, 1.5 * ui.s, th.text)
		}
		// The first entry follows the system; a rule sets it apart from the devices.
		if idx == 0 && i < visible - 1 do fill_rect(ui.c, S(ui, {ir.x + 1, ir.y + ITEM, ir.w - 2, 1}), th.popup_line)
		if it.clicked { picked = idx; close = true }
	}
	return
}
