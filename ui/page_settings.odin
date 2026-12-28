package voz_ui

import "../config"
import "veil:input"
import v "veil:ui"

// Settings page: the global shortcuts, then how voz starts and closes. Click a row, press a combination.

@(private, rodata)
ACTION_TEXT := [config.Hotkey_Action]string{
	.Toggle_Bypass = "Bypass",
	.Toggle_Mute   = "Mute",
	.Push_To_Talk  = "Push to talk",
}

@(private) SETTINGS_HEAD :: 34

@(private)
page_settings :: proc(c: ^v.Context, p: ^Panel, m: ^Panel_Model, res: ^Panel_Result) {
	// The three cards share the page, like every tab.
	app_rows: f32 = m.autostart_allowed ? 2 : 1
	row_h := (CONTENT_H - 16 - 3 * (SETTINGS_HEAD + 6)) / (5 + app_rows)
	inks := pal(c)
	if card(c, v.dip(SETTINGS_HEAD + 3 * row_h + 6)) {
		card_head(c, "Shortcuts", SETTINGS_HEAD)
		for action in config.Hotkey_Action do shortcut_row(c, p, m, res, action, row_h)
	}
	// Start with Windows only in release builds.
	if card(c, v.dip(SETTINGS_HEAD + app_rows * row_h + 6)) {
		card_head(c, "General", SETTINGS_HEAD)
		tray, auto := m.close_to_tray, m.start_with_windows
		if setting(c, v.id_root("tray"), row_h, {name = "Close to tray", on = &tray}).switched do res.close_to_tray_flip = true
		if m.autostart_allowed && setting(c, v.id_root("autostart"), row_h, {name = "Start with Windows", on = &auto, line = true}).switched do res.autostart_flip = true
	}
	// What this is, and the file behind it: EQ band types and anything else not on a page live there.
	if card(c, v.fill()) {
		card_head(c, "About", SETTINGS_HEAD)
		if v.row(c, {width = v.fill(), height = v.dip(row_h), pad = v.pad_xy(CARD_PAD, 0), align = .Center}) {
			text(c, "voz", c.theme.text[.Body], inks.text, v.fill())
			text(c, VOZ_VERSION, c.theme.text[.Body], inks.sub)
		}
		if v.row(c, {width = v.fill(), height = v.dip(row_h), pad = v.pad_xy(CARD_PAD, 0), gap = 12, align = .Center}) {
			rule(c)
			text(c, "Config file", c.theme.text[.Body], inks.text)
			text(c, "EQ band types and other options", c.theme.text[.Caption], inks.sub, v.fill())
			if v.button(c, "Open").clicked do res.open_config = true
		}
	}
}

@(private)
shortcut_row :: proc(c: ^v.Context, p: ^Panel, m: ^Panel_Model, res: ^Panel_Result, action: config.Hotkey_Action, height: f32) {
	inks := pal(c)
	if v.row(c, {width = v.fill(), height = v.dip(height), pad = v.pad_xy(10, 3)}) {
		if action != min(config.Hotkey_Action) do rule(c)
		if v.row(c, {
			flags = {.Clickable, .Focusable}, width = v.fill(), height = v.fill(), pad = v.pad_xy(CARD_PAD - 10, 0), gap = 12, align = .Center,
		}, id = v.id_root("shortcut", int(action))) {
			b := v.parent_box(c)
			b.ring = .Inside
			s := v.signal(c, b)
			mine := p.capturing && p.capture_action == action
			if s.clicked {
				if mine do p.capturing = false
				else {
					p.capturing, p.capture_action, p.capture_mods, p.capture_refused = true, action, {}, false
					v.focus(c, b.id, c.focus_ring)
				}
			} else if mine && (c.focus != b.id || !c.frame.window_active) {
				p.capturing = false // a click elsewhere or leaving the window cancels
			}
			if p.capturing && p.capture_action == action && !s.clicked do capture_keys(c, b, p, res)
			mine = p.capturing && p.capture_action == action
			if mine do b.flags += {.Raw_Keys}
			b.paint = {fill = v.color_alpha(v.color_mix(inks.card, inks.ctrl_hover, 0.6 + 0.3 * s.down_t), mine ? 1 : s.hot_t), radii = 5}

			hk := m.hotkeys[action]
			taken := m.hotkey_taken[action] && hk.key != .None
			text(c, ACTION_TEXT[action], c.theme.text[.Body], inks.text)
			note, note_ink := "", inks.sub
			switch {
			case mine && p.capture_refused: note, note_ink = "Letters need Ctrl, Alt or Win", inks.amber
			case mine:                      note = "Esc cancels, Backspace clears"
			case taken:                     note, note_ink = "In use by another app", inks.amber
			}
			text(c, note, c.theme.text[.Caption], note_ink, v.fill(), .End)

			// Always a key cap, so every row looks clickable.
			buf: [64]u8
			keys, tail: string
			ink, line := inks.text, v.color_mix(inks.card, inks.text, 0.18 + 0.14 * s.hot_t)
			switch {
			case mine:
				keys = hotkey_text({mods = p.capture_mods}, buf[:], true)
				if p.capture_mods != {} do tail = "key" // the part still to come, dimmed
				line = inks.accent
			case hk.key == .None:
				keys, ink = "Not set", inks.sub
			case:
				keys = hotkey_text(hk, buf[:])
				if taken do line = inks.amber // amber only for a conflict
			}
			if v.row(c, {width = v.fit(min = 128), height = v.dip(30), pad = v.pad_xy(14, 0), justify = .Center, align = .Center}) {
				cap := v.parent_box(c)
				cap.paint = {fill = inks.ctrl, stroke = line, stroke_width = mine ? 2 : 1, radii = 5}
				text(c, keys, c.theme.text[.Body], ink)
				if tail != "" do text(c, tail, c.theme.text[.Body], inks.faint)
				v.box_describe(b, .Key_Recorder, ACTION_TEXT[action], keys)
			}
		}
	}
}

@(private)
capture_keys :: proc(c: ^v.Context, b: ^v.Box, p: ^Panel, res: ^Panel_Result) {
	it := v.inputs(c, b)
	for q in v.input_next(&it) {
		q.used = true
		e, is_key := q.event.(input.Key_Event)
		if !is_key || e.repeat do continue
		mods := mods_from(e.mods)
		if mod, is_mod := mod_of(e.key); is_mod {
			p.capture_mods = e.down ? mods + {mod} : mods - {mod}
			continue
		}
		p.capture_mods = mods
		if !e.down && e.key != .Print_Screen do continue // Print Screen sends only a key up
		hk := config.Hotkey{mods, vk_key(u32(e.key))} // veil's key codes are Windows' own
		switch {
		case hk.key == .None:
			continue
		case hk == {{}, .Escape}:
		case hk == {{}, .Backspace}, hk == {{}, .Delete}:
			res.hotkey_set, res.hotkey_action, res.hotkey = true, p.capture_action, {}
		case config.hotkey_bindable(hk):
			res.hotkey_set, res.hotkey_action, res.hotkey = true, p.capture_action, hk
		case:
			p.capture_refused = true
			continue
		}
		p.capturing = false
		return
	}
}

@(private)
mods_from :: proc(m: input.Mods) -> (out: config.Hotkey_Mods) {
	if .Ctrl in m do out += {.Ctrl}
	if .Shift in m do out += {.Shift}
	if .Alt in m do out += {.Alt}
	if .Win in m do out += {.Super}
	return
}

@(private)
mod_of :: proc(k: input.Key) -> (config.Hotkey_Mod, bool) {
	#partial switch k {
	case .Ctrl:                 return .Ctrl, true
	case .Shift:                return .Shift, true
	case .Alt:                  return .Alt, true
	case .Left_Win, .Right_Win: return .Super, true
	}
	return .Ctrl, false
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
