package ui

import "../config"

// Shortcuts page: the Mute switch and the global shortcuts. Click a row, press a combination.

@(private, rodata)
ACTION_TEXT := [config.Hotkey_Action][2]string{
	.Toggle_Bypass = {"Bypass", "Pass the mic through untouched"},
	.Toggle_Mute   = {"Mute", "Silence the output, on / off"},
	.Push_To_Talk  = {"Push to talk", "Muted except while you hold it"},
}

@(private)
page_shortcuts :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32, res: ^Panel_Result) {
	th := &ui.th
	if back_header(ui, u32(Ctl.Back), RX, HEADER + 16, "Shortcuts") do p.page = .Main

	if p.capturing && ui.key != .None {
		hk := config.Hotkey{mods = ui.mods, key = ui.key}
		bare := hk.mods == {}
		switch {
		case bare && hk.key == .Escape:
			p.capturing = false
		case bare && (hk.key == .Backspace || hk.key == .Delete):
			res.hotkey_set, res.hotkey_action, res.hotkey = true, p.capture_action, {}
			p.capturing = false
		case config.hotkey_bindable(hk):
			res.hotkey_set, res.hotkey_action, res.hotkey = true, p.capture_action, hk
			p.capturing = false
		case:
			p.capture_refused = true
		}
	}

	y: f32 = HEADER + 40
	card(ui, {RX, y, RW, 48})
	muted := m.muted
	if toggle(ui, u32(Ctl.Shortcuts_Base) + 1, RX + 16, y + 24, "Mute", &muted) do res.mute = true
	state := "Off: your voice goes out"
	if m.muted do state = "Nothing goes out"
	else if m.ptt do state = m.talking ? "Push-to-talk: talking" : "Push-to-talk: muted until held"
	label(ui, &ui.f.caption, RX + RW - 16, y + 24, state, m.muted || (m.ptt && !m.talking) ? th.amber : th.faint, .Right)
	y += 48 + 8

	ROW :: 56
	rows_h := f32(len(config.Hotkey_Action)) * ROW
	card(ui, {RX, y, RW, 40 + rows_h + 6})
	label(ui, &ui.f.strong, RX + 16, y + 22, "Global shortcuts", th.text)
	label(ui, &ui.f.caption, RX + RW - 16, y + 22, "work in any app", th.faint, .Right)
	ry := y + 40
	in_row := false
	for action in config.Hotkey_Action {
		row := Rect{RX + 6, ry, RW - 12, ROW}
		in_row |= rect_contains(row, ui.mx, ui.my)
		it := interact(ui, u32(Ctl.Shortcuts_Base) + 10 + u32(action), row)
		this := p.capturing && p.capture_action == action
		if it.clicked {
			if this {
				p.capturing = false
			} else {
				p.capturing, p.capture_action, p.capture_refused = true, action, false
			}
			this = p.capturing && p.capture_action == action
		}
		if it.hover || this do fill_rrect(ui.c, S(ui, row), CTRL_RADIUS * ui.s, mix(th.card, th.ctrl_hover, it.held ? 0.9 : 0.6))

		cy := ry + ROW / 2
		hk := m.hotkeys[action]
		taken := m.hotkey_taken[action] && hk.key != .None
		label(ui, &ui.f.body, RX + 16, cy - 9, ACTION_TEXT[action][0], th.text)
		label(ui, &ui.f.caption, RX + 16, cy + 10, taken ? "Taken by another app: pick another" : ACTION_TEXT[action][1], taken ? th.red : th.faint)

		buf: [64]u8
		text: string
		ink, line := th.text, th.card_line
		switch {
		case this:
			text = hotkey_text({mods = ui.mods}, buf[:], true)
			ink, line = th.accent, th.accent
		case hk.key == .None:
			text, ink = "Not set", th.faint
		case:
			text = hotkey_text(hk, buf[:])
			if taken do line = th.red
		}
		keycap(ui, RX + RW - 16, cy, text, ink, line)
		ry += ROW
	}
	if p.capturing && ui.pressed && !in_row do p.capturing = false // a click elsewhere cancels
	y += 40 + rows_h + 6 + 18

	hint, hint_ink := "Click a shortcut to change it.", th.faint
	if p.capturing {
		hint, hint_ink = "Press the keys together.  Esc cancels  ·  Backspace clears", th.sub
		if p.capture_refused do hint, hint_ink = "Add Ctrl, Alt or Win to that key. Esc cancels.", th.amber
	}
	label(ui, &ui.f.caption, RX + 16, y, hint, hint_ink, .Left, RW - 32)
}

// A key cap right-aligned at x.
@(private)
keycap :: proc(ui: ^Ui, x, cy: f32, text: string, ink, line: Color) {
	th := &ui.th
	w := max(text_width(ui.gc, &ui.f.body, text) / ui.s + 24, 84)
	r := S(ui, {x - w, cy - 15, w, 30})
	fill_rrect(ui.c, r, CTRL_RADIUS * ui.s, th.ctrl)
	stroke_rrect(ui.c, r, CTRL_RADIUS * ui.s, max(1, ui.s), line)
	label(ui, &ui.f.body, x - w / 2, cy, text, ink, .Center)
}

// "Ctrl+Shift+B" with the modifier names people know on this OS. waiting: the modifiers held
// so far and "…" for the key still to come, or "Press a shortcut…" if none.
hotkey_text :: proc(hk: config.Hotkey, buf: []u8, waiting := false) -> string {
	SUPER :: "Win" when ODIN_OS == .Windows else ("Cmd" when ODIN_OS == .Darwin else "Super")
	NAMES :: [config.Hotkey_Mod]string{.Ctrl = "Ctrl", .Shift = "Shift", .Alt = "Alt", .Super = SUPER}
	if waiting && hk.mods == {} do return "Press a shortcut…"
	names := NAMES
	n := 0
	for mod in config.Hotkey_Mod {
		if mod not_in hk.mods do continue
		n += copy(buf[n:], names[mod])
		n += copy(buf[n:], "+")
	}
	n += copy(buf[n:], waiting ? "…" : config.KEY_NAMES[hk.key])
	return string(buf[:n])
}
