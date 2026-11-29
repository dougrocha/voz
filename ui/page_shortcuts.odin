package ui

import "../config"

// Settings page: the global shortcuts, then how voz starts and closes. Click a row, press a combination.

@(private, rodata)
ACTION_TEXT := [config.Hotkey_Action]string{
	.Toggle_Bypass = "Bypass",
	.Toggle_Mute   = "Mute",
	.Push_To_Talk  = "Push to talk",
}

@(private)
page_shortcuts :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32, res: ^Panel_Result) {
	th := &ui.th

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

	y: f32 = HEADER

	HEAD :: SETTINGS_HEAD
	app_rows: f32 = m.autostart_allowed ? 2 : 1
	ROW := settings_row(app_rows)
	rows_h := f32(len(config.Hotkey_Action)) * ROW
	card(ui, {RX, y, RW, HEAD + rows_h + 6})
	label(ui, &ui.f.strong, RX + 16, y + HEAD / 2 + 2, "Shortcuts", th.text)
	ry := y + HEAD
	in_row := false
	for action in config.Hotkey_Action {
		row := Rect{RX + 10, ry + 3, RW - 20, ROW - 6}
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
		label(ui, &ui.f.body, RX + 16, cy, ACTION_TEXT[action], th.text)

		buf: [64]u8
		text, tail: string
		ink, line := th.text, mix(th.card, th.text, 0.18) // an outline, like the header buttons
		switch {
		case this:
			text = hotkey_text({mods = ui.mods}, buf[:], true)
			if ui.mods != {} do tail = "key" // the part still to come, dimmed
			ink, line = th.accent, th.accent // focus; a refusal shows in the hint
		case hk.key == .None:
			text, ink = "Not set", th.sub
		case:
			text = hotkey_text(hk, buf[:])
			if taken do line = th.amber // amber only for a conflict
		}
		// Always a key cap, so every row looks clickable; notes sit left of it.
		if !this && !taken && it.hover do line = mix(th.card, th.text, 0.32)
		kw := keycap(ui, RX + RW - 16, cy, text, ink, line, tail)
		note, note_ink := "", th.sub
		switch {
		case this && p.capture_refused: note, note_ink = "Letters need Ctrl, Alt or Win", th.amber
		case this:                     note = "Esc cancels, Backspace clears"
		case taken:                    note, note_ink = "In use by another app", th.amber
		}
		name_w := text_width(ui.gc, &ui.f.body, ACTION_TEXT[action]) / ui.s
	if len(note) > 0 do label(ui, &ui.f.caption, RX + RW - 16 - kw - 12, cy, note, note_ink, .Right, RW - 32 - kw - 12 - name_w - 16) // never over the row name
		if action != config.Hotkey_Action(len(config.Hotkey_Action) - 1) do fill_rect(ui.c, S(ui, {RX + 16, ry + ROW, RW - 32, 1}), th.card_line)
		ry += ROW
	}
	if p.capturing && ui.pressed && !in_row do p.capturing = false // a click elsewhere cancels
	// How voz starts and closes (Start with Windows only in release builds).
	gy := ry + 6 + 8
	card(ui, {RX, gy, RW, HEAD + app_rows * ROW})
	label(ui, &ui.f.strong, RX + 16, gy + HEAD / 2 + 2, "General", th.text)
	ry = gy + HEAD - 4
	if m.autostart_allowed do fill_rect(ui.c, S(ui, {RX + 16, ry + ROW, RW - 32, 1}), th.card_line)
	cy := ry + ROW / 2
	tray := m.close_to_tray
	if switch_row(ui, Ctl(u32(Ctl.Shortcuts_Base) + 2), RX, RW, cy, "Close to tray", &tray) do res.close_to_tray_flip = true
	cy += ROW
	if m.autostart_allowed {
		auto := m.start_with_windows
		if switch_row(ui, Ctl(u32(Ctl.Shortcuts_Base) + 3), RX, RW, cy, "Start with Windows", &auto) do res.autostart_flip = true
	}

	// What this is, and the file behind it: EQ band types and anything else not on a page live there.
	ay := gy + HEAD + app_rows * ROW + 8
	card(ui, {RX, ay, RW, HEAD + 2 * ROW - 4})
	label(ui, &ui.f.strong, RX + 16, ay + HEAD / 2 + 2, "About", th.text)
	cy = ay + HEAD - 4 + ROW / 2
	label(ui, &ui.f.body, RX + 16, cy, "voz", th.text)
	label(ui, &ui.f.body, RX + RW - 16, cy, VOZ_VERSION, th.sub, .Right)
	fill_rect(ui.c, S(ui, {RX + 16, cy + ROW / 2, RW - 32, 1}), th.card_line)
	cy += ROW
	label(ui, &ui.f.body, RX + 16, cy, "Config file", th.text)
	label(ui, &ui.f.caption, RX + 16 + 92, cy, "EQ band types and other options", th.sub)
	open := Rect{RX + RW - 16 - 64, cy - 14, 64, 28}
	it := interact(ui, u32(Ctl.Shortcuts_Base) + 4, open)
	fill_rrect(ui.c, S(ui, open), CTRL_RADIUS * ui.s, it.hover ? th.ctrl_hover : th.ctrl)
	stroke_rrect(ui.c, S(ui, open), CTRL_RADIUS * ui.s, max(1, ui.s), mix(th.card, th.text, 0.18))
	label(ui, &ui.f.body, open.x + open.w / 2, cy, "Open", th.text, .Center)
	if it.clicked do res.open_config = true
}

SETTINGS_HEAD :: 36

// Row pitch on Settings: the three cards share the page down to the meter baseline, like every tab.
settings_row :: proc "contextless" (app_rows: f32) -> f32 {
	return (CONTENT_BOTTOM - HEADER - 3 * SETTINGS_HEAD - 18) / (5 + app_rows)
}

// A key cap right-aligned at x.
@(private)
keycap :: proc(ui: ^Ui, x, cy: f32, text: string, ink, line: Color, tail := "") -> (w: f32) {
	th := &ui.th
	tw := text_width(ui.gc, &ui.f.body, text) / ui.s
	tlw := text_width(ui.gc, &ui.f.body, tail) / ui.s
	w = max(tw + tlw + 28, 128)
	r := S(ui, {x - w, cy - 15, w, 30})
	fill_rrect(ui.c, r, CTRL_RADIUS * ui.s, th.ctrl)
	stroke_rrect(ui.c, r, CTRL_RADIUS * ui.s, max(1, ui.s), line)
	if line == th.accent do stroke_rrect(ui.c, rect_inset(r, ui.s), CTRL_RADIUS * ui.s, max(1, ui.s), line) // capturing: 2 px, so focus wins
	x0 := x - w / 2 - (tw + tlw) / 2
	label(ui, &ui.f.body, x0, cy, text, ink)
	if len(tail) > 0 do label(ui, &ui.f.body, x0 + tw, cy, tail, th.faint)
	return
}

// "Ctrl+Shift+B" with the modifier names people know on this OS. waiting: the modifiers held
// so far with a trailing "+" for the key still to come, or "Press keys" if none.
hotkey_text :: proc(hk: config.Hotkey, buf: []u8, waiting := false) -> string {
	SUPER :: "Win" when ODIN_OS == .Windows else ("Cmd" when ODIN_OS == .Darwin else "Super")
	NAMES :: [config.Hotkey_Mod]string{.Ctrl = "Ctrl", .Shift = "Shift", .Alt = "Alt", .Super = SUPER}
	if waiting && hk.mods == {} do return "Press a shortcut"
	names := NAMES
	n := 0
	for mod in config.Hotkey_Mod {
		if mod not_in hk.mods do continue
		n += copy(buf[n:], names[mod])
		n += copy(buf[n:], "+")
	}
	if !waiting do n += copy(buf[n:], config.KEY_NAMES[hk.key])
	return string(buf[:n])
}
