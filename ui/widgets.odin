package ui

import "core:math"

// Immediate-mode widgets in voz's own style: graphite surfaces, borderless filled controls, one
// violet accent. Layout is in logical units (96 DPI); `s` scales to physical pixels at draw time.
// One widget may be `active` (pressed/dragging).

Theme :: struct {
	dark:        bool,
	bg:          Color, // window
	card:        Color,
	card_line:   Color,
	ctrl:        Color, // control fill (dropdown, toggle off)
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
	on_accent:   Color, // text on accent
	knob:        Color, // slider thumb, toggle knob
	track:       Color, // slider rail
	meter_bg:    Color,
	gated:       Color,
	green:       Color,
	red:         Color,
	amber:       Color,
	close_hover: Color, // title bar close button
	shadow:      Color,
}

theme_make :: proc "contextless" (dark: bool) -> Theme {
	if dark {
		return {
			dark = true,
			bg = rgb(14, 15, 18), card = rgb(23, 25, 29), card_line = rgb(31, 34, 39),
			ctrl = rgb(35, 38, 44), ctrl_hover = rgb(43, 47, 54), ctrl_press = rgb(30, 33, 38),
			popup = rgb(28, 31, 36), popup_line = rgb(46, 50, 57),
			text = rgb(237, 238, 240), sub = rgb(160, 165, 174), faint = rgb(107, 112, 122), disabled = rgb(74, 78, 86),
			accent = rgb(165, 148, 255), accent_hover = rgb(182, 168, 255), on_accent = rgb(21, 18, 31),
			knob = rgb(242, 242, 245), track = rgb(44, 48, 55),
			meter_bg = rgb(11, 12, 14), gated = rgb(7, 8, 9),
			green = rgb(91, 228, 155), red = rgb(255, 92, 108), amber = rgb(255, 181, 71),
			close_hover = rgb(229, 56, 76),
			shadow = Color(0x80000000),
		}
	}
	return {
		dark = false,
		bg = rgb(240, 240, 243), card = rgb(255, 255, 255), card_line = rgb(228, 229, 234),
		ctrl = rgb(238, 239, 242), ctrl_hover = rgb(229, 230, 235), ctrl_press = rgb(221, 222, 228),
		popup = rgb(255, 255, 255), popup_line = rgb(225, 227, 232),
		text = rgb(22, 23, 26), sub = rgb(92, 97, 107), faint = rgb(142, 147, 156), disabled = rgb(184, 188, 196),
		accent = rgb(107, 79, 240), accent_hover = rgb(92, 64, 224), on_accent = rgb(255, 255, 255),
		knob = rgb(255, 255, 255), track = rgb(222, 224, 229),
		meter_bg = rgb(236, 237, 240), gated = rgb(220, 221, 226),
		green = rgb(24, 168, 102), red = rgb(229, 56, 76), amber = rgb(217, 138, 0),
		close_hover = rgb(229, 56, 76),
		shadow = Color(0x28000000),
	}
}

Fonts :: struct {
	body:   Font, // 14
	strong: Font, // 14 semibold
	caption: Font, // 12
	small:  Font, // 10.5
	small_strong: Font, // 10.5 semibold
	title:  Font, // 15 semibold, the wordmark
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

	active:   u32,  // widget holding the mouse
	blocked:  bool, // a popup owns input; base widgets don't react
	cursor:   Cursor,
}

// Logical → physical.
S :: #force_inline proc "contextless" (ui: ^Ui, r: Rect) -> Rect {
	return {r.x * ui.s, r.y * ui.s, r.w * ui.s, r.h * ui.s}
}

ui_begin :: proc "contextless" (ui: ^Ui) {
	ui.cursor = .Arrow
}

ui_end :: proc "contextless" (ui: ^Ui) {
	if ui.released || !ui.down do ui.active = 0
	ui.pressed, ui.released, ui.wheel = false, false, 0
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

// ---------------------------------------------------------------------------

CARD_R :: 12 // card corner radius
CTRL_R :: 8  // control corner radius

card :: proc(ui: ^Ui, r: Rect) {
	p := S(ui, r)
	fill_rrect(ui.c, p, CARD_R * ui.s, ui.th.card)
	stroke_rrect(ui.c, p, CARD_R * ui.s, max(1, ui.s), ui.th.card_line)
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
	fill := enabled ? (it.hover || it.held ? th.accent_hover : th.accent) : th.disabled
	fill_rrect(ui.c, S(ui, {x0 - 2, cy - 2, x1 - x0 + 4, 4}), 2 * ui.s, th.track)
	fill_rrect(ui.c, S(ui, {x0 - 2, cy - 2, tx - x0 + 2, 4}), 2 * ui.s, fill)

	// Thumb: a solid knob that grows a little under the mouse.
	rad: f32 = it.held || it.hover ? THUMB + 1 : THUMB
	if enabled do fill_shadow(ui.c, S(ui, {tx - rad, cy - rad + 1, 2 * rad, 2 * rad}), rad * ui.s, 3 * ui.s, th.shadow)
	fill_circle(ui.c, tx * ui.s, cy * ui.s, rad * ui.s, enabled ? th.knob : th.track)
	if enabled do fill_circle(ui.c, tx * ui.s, cy * ui.s, 3 * ui.s, fill)
	return changed
}

// Toggle with its label to the right. Returns true when *v flipped.
toggle :: proc(ui: ^Ui, id: u32, x, cy: f32, text: string, v: ^bool) -> bool {
	th := &ui.th
	TW, TH :: 36, 20
	lw := text_width(ui.gc, &ui.f.body, text) / ui.s
	it := interact(ui, id, {x, cy - 16, TW + 10 + lw, 32})
	if it.clicked do v^ = !v^

	pill := S(ui, {x, cy - TH / 2, TW, TH})
	knob: f32 = it.held ? 6.5 : 7
	if v^ {
		fill_rrect(ui.c, pill, TH / 2 * ui.s, it.hover ? th.accent_hover : th.accent)
		fill_circle(ui.c, (x + TW - 10) * ui.s, cy * ui.s, knob * ui.s, th.knob)
	} else {
		fill_rrect(ui.c, pill, TH / 2 * ui.s, it.hover ? th.ctrl_hover : th.ctrl)
		fill_circle(ui.c, (x + 10) * ui.s, cy * ui.s, knob * ui.s, th.faint)
	}
	label(ui, &ui.f.body, x + TW + 10, cy, text, th.text)
	return it.clicked
}

// Closed dropdown. Returns true when clicked (caller opens its popup).
dropdown :: proc(ui: ^Ui, id: u32, r: Rect, text: string) -> bool {
	th := &ui.th
	it := interact(ui, id, r)
	p := S(ui, r)
	fill_rrect(ui.c, p, CTRL_R * ui.s, it.held ? th.ctrl_press : (it.hover ? th.ctrl_hover : th.ctrl))
	label(ui, &ui.f.body, r.x + 12, r.y + r.h * 0.5, text, th.text, .Left, r.w - 44)
	chevron_down(ui.c, (r.x + r.w - 18) * ui.s, (r.y + r.h * 0.5) * ui.s, 4 * ui.s, 1.4 * ui.s, th.sub)
	return it.clicked
}

// Card row that navigates somewhere. Returns true when clicked.
nav_card :: proc(ui: ^Ui, id: u32, r: Rect, title, detail: string) -> bool {
	th := &ui.th
	it := interact(ui, id, r)
	p := S(ui, r)
	fill_rrect(ui.c, p, CARD_R * ui.s, it.hover ? mix(th.card, th.ctrl_hover, 0.6) : th.card)
	stroke_rrect(ui.c, p, CARD_R * ui.s, max(1, ui.s), th.card_line)
	cy := r.y + r.h * 0.5
	label(ui, &ui.f.body, r.x + 16, cy, title, th.text)
	tw := text_width(ui.gc, &ui.f.body, title) / ui.s
	label(ui, &ui.f.caption, r.x + 16 + tw + 10, cy, detail, th.faint)
	chevron_right(ui.c, (r.x + r.w - 20) * ui.s, cy * ui.s, 4.5 * ui.s, 1.4 * ui.s, it.hover ? th.text : th.sub)
	return it.clicked
}

// Back button (chevron) with a page title. Returns true when clicked.
back_header :: proc(ui: ^Ui, id: u32, x, cy: f32, title: string) -> bool {
	th := &ui.th
	it := interact(ui, id, {x, cy - 16, 32, 32})
	if it.hover do fill_rrect(ui.c, S(ui, {x, cy - 16, 32, 32}), CTRL_R * ui.s, th.ctrl_hover)
	chevron_left(ui.c, (x + 16) * ui.s, cy * ui.s, 5 * ui.s, 1.6 * ui.s, th.text)
	label(ui, &ui.f.strong, x + 42, cy, title, th.text)
	return it.clicked
}

Caption_Button :: enum u8 { Minimize, Close }

// Title bar button (voz draws its own title bar). Returns true when clicked.
caption_button :: proc(ui: ^Ui, id: u32, r: Rect, kind: Caption_Button) -> bool {
	th := &ui.th
	it := interact(ui, id, r)
	ink := th.sub
	if it.hover {
		bg := kind == .Close ? th.close_hover : th.ctrl_hover
		if it.held do bg = mix(bg, th.bg, 0.25)
		fill_rrect(ui.c, S(ui, rect_inset(r, 4)), CTRL_R * ui.s, bg)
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
list_popup :: proc(ui: ^Ui, id: u32, anchor: Rect, items: []string, sel: int, scroll: ^int, bottom: f32) -> (picked: int, close: bool) {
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
	fill_shadow(ui.c, {p.x, p.y + 6 * ui.s, p.w, p.h}, 10 * ui.s, 16 * ui.s, th.shadow)
	fill_rrect(ui.c, p, 10 * ui.s, th.popup)
	stroke_rrect(ui.c, p, 10 * ui.s, max(1, ui.s), th.popup_line)

	for i in 0 ..< visible {
		idx := scroll^ + i
		ir := Rect{r.x + PAD, r.y + PAD + f32(i) * ITEM, r.w - 2 * PAD, ITEM}
		it := interact(ui, id + u32(idx) + 1, ir)
		if it.hover {
			tint: f32 = it.held ? 0.05 : 0.08 // subtle fill over the popup, either theme
			fill_rrect(ui.c, S(ui, rect_inset(ir, 1)), 6 * ui.s, mix(th.popup, th.text, tint))
		}
		if idx == sel do fill_circle(ui.c, (ir.x + ir.w - 14) * ui.s, (ir.y + ITEM * 0.5) * ui.s, 3 * ui.s, th.accent)
		label(ui, &ui.f.body, ir.x + 10, ir.y + ITEM * 0.5, items[idx], idx == sel ? th.accent : th.text, .Left, ir.w - 36)
		if it.clicked { picked = idx; close = true }
	}
	return
}
