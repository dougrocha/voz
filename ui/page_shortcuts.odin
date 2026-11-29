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
	if back_header(ui, u32(Ctl.Back), RX, HEADER + 16, "Settings") do p.page = .Main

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

	ROW :: 44
	rows_h := f32(len(config.Hotkey_Action)) * ROW
	card(ui, {RX, y, RW, rows_h + 12})
	ry := y + 6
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
		label(ui, &ui.f.body, RX + 16, cy, ACTION_TEXT[action], th.text)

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
		// Unbound: just dim words. Bound or capturing: a key cap. Notes sit left of it.
		kw: f32 = 0
		if hk.key == .None && !this {
			label(ui, &ui.f.body, RX + RW - 16, cy, text, ink, .Right)
			kw = text_width(ui.gc, &ui.f.body, text) / ui.s
		} else {
			kw = keycap(ui, RX + RW - 16, cy, text, ink, line)
		}
		note, note_ink := "", th.faint
		switch {
		case this && p.capture_refused: note, note_ink = "Add Ctrl, Alt or Win", th.amber
		case this:                     note = "Esc cancels, Backspace clears"
		case taken:                    note, note_ink = "Taken by another app", th.red
		}
		if len(note) > 0 do label(ui, &ui.f.caption, RX + RW - 16 - kw - 12, cy, note, note_ink, .Right)
		ry += ROW
	}
	if p.capturing && ui.pressed && !in_row do p.capturing = false // a click elsewhere cancels
	y += rows_h + 12 + 8

	// Start with Windows only exists in release builds.
	app_rows: f32 = m.autostart_allowed ? 2 : 1
	card(ui, {RX, y, RW, app_rows * ROW + 12})
	if m.autostart_allowed do fill_rect(ui.c, S(ui, {RX + 16, y + 6 + ROW, RW - 32, 1}), th.card_line)
	cy := y + 6 + ROW / 2
	tray := m.close_to_tray
	if switch_row(ui, Ctl(u32(Ctl.Shortcuts_Base) + 2), RX, RW, cy, "Close to tray", &tray) do res.close_to_tray_flip = true
	cy += ROW
	if m.autostart_allowed {
		auto := m.start_with_windows
		if switch_row(ui, Ctl(u32(Ctl.Shortcuts_Base) + 3), RX, RW, cy, "Start with Windows", &auto) do res.autostart_flip = true
	}
}

// A key cap right-aligned at x.
@(private)
keycap :: proc(ui: ^Ui, x, cy: f32, text: string, ink, line: Color) -> (w: f32) {
	th := &ui.th
	w = max(text_width(ui.gc, &ui.f.body, text) / ui.s + 28, 104)
	r := S(ui, {x - w, cy - 15, w, 30})
	fill_rrect(ui.c, r, CTRL_RADIUS * ui.s, th.ctrl)
	stroke_rrect(ui.c, r, CTRL_RADIUS * ui.s, max(1, ui.s), line)
	label(ui, &ui.f.body, x - w / 2, cy, text, ink, .Center)
	return
}

// "Ctrl+Shift+B" with the modifier names people know on this OS. waiting: the modifiers held
// so far with a trailing "+" for the key still to come, or "Press keys" if none.
hotkey_text :: proc(hk: config.Hotkey, buf: []u8, waiting := false) -> string {
	SUPER :: "Win" when ODIN_OS == .Windows else ("Cmd" when ODIN_OS == .Darwin else "Super")
	NAMES :: [config.Hotkey_Mod]string{.Ctrl = "Ctrl", .Shift = "Shift", .Alt = "Alt", .Super = SUPER}
	if waiting && hk.mods == {} do return "Press keys"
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
