package ui

import win "core:sys/windows"

import "../config"

@(private) MOD_ALT      :: 0x0001
@(private) MOD_CONTROL  :: 0x0002
@(private) MOD_SHIFT    :: 0x0004
@(private) MOD_WIN      :: 0x0008
@(private) MOD_NOREPEAT :: 0x4000

// Registers every bound shortcut. One another app already owns is marked taken and becomes the
// panel notice. Ends a push-to-talk press, since its key may have changed.
@(private)
hotkeys_register :: proc(app: ^App) {
	hotkeys_unregister(app)
	app.hotkeys_paused = false
	app.notice_len = 0
	app.hotkey_taken = {}
	app.ptt_held = false
	win.KillTimer(app.hwnd, TIMER_PTT)
	for hk, action in app.cfg.hotkeys {
		vk := key_vk(hk.key)
		if vk == 0 do continue
		mods: u32 = MOD_NOREPEAT
		if .Ctrl in hk.mods do mods |= MOD_CONTROL
		if .Shift in hk.mods do mods |= MOD_SHIFT
		if .Alt in hk.mods do mods |= MOD_ALT
		if .Super in hk.mods do mods |= MOD_WIN
		if win.RegisterHotKey(app.hwnd, i32(action) + 1, mods, vk) do continue

		app.hotkey_taken[action] = true
		twice := false // voz.toml can give two actions the same keys; the panel can't
		for other, a in app.cfg.hotkeys do if a < action && other == hk do twice = true
		buf: [64]u8
		n := copy(app.notice_buf[:], "Shortcut ")
		n += copy(app.notice_buf[n:], hotkey_text(hk, buf[:]))
		n += copy(app.notice_buf[n:], twice ? " is set twice in voz.toml." : " is taken by another app; pick another in Shortcuts.")
		app.notice_len = n
	}
}

// While the panel captures a new shortcut, so pressing a bound one records it instead of firing.
@(private)
hotkeys_pause :: proc(app: ^App) {
	hotkeys_unregister(app)
	app.hotkeys_paused = true
	app.ptt_held = false
	win.KillTimer(app.hwnd, TIMER_PTT)
	publish(app)
}

@(private)
hotkeys_unregister :: proc(app: ^App) {
	for action in config.Hotkey_Action do win.UnregisterHotKey(app.hwnd, i32(action) + 1)
}

// Push-to-talk is on when its shortcut is registered. A taken one would leave voz muted for
// good, so it doesn't count.
@(private)
ptt_mode :: proc(app: ^App) -> bool {
	return app.cfg.hotkeys[.Push_To_Talk].key != .None && !app.hotkey_taken[.Push_To_Talk]
}

// RegisterHotKey reports key down only. Poll for the release while held, nothing otherwise.
@(private)
ptt_press :: proc(app: ^App) {
	if app.ptt_held do return
	app.ptt_held = true
	publish(app)
	win.SetTimer(app.hwnd, TIMER_PTT, PTT_POLL_MS, nil)
	render(app, false)
}

@(private)
ptt_poll :: proc(app: ^App) {
	vk := key_vk(app.cfg.hotkeys[.Push_To_Talk].key)
	if vk != 0 && u16(win.GetAsyncKeyState(i32(vk))) & 0x8000 != 0 do return
	app.ptt_held = false
	win.KillTimer(app.hwnd, TIMER_PTT)
	publish(app)
	render(app, false)
}

// The modifiers held right now, for a key message on this thread.
@(private)
mods_held :: proc() -> config.Hotkey_Mods {
	down :: proc(vk: i32) -> bool { return u16(win.GetKeyState(vk)) & 0x8000 != 0 }
	m: config.Hotkey_Mods
	if down(win.VK_CONTROL) do m += {.Ctrl}
	if down(win.VK_SHIFT) do m += {.Shift}
	if down(win.VK_MENU) do m += {.Alt}
	if down(win.VK_LWIN) || down(win.VK_RWIN) do m += {.Super}
	return m
}

// The config key for a virtual-key code; .None for modifiers and keys voz doesn't name.
vk_key :: proc(vk: u32) -> config.Key {
	if vk == 0 do return .None
	for k in config.Key do if key_vk(k) == vk do return k
	return .None
}

// Windows virtual-key code, 0 for .None.
key_vk :: proc(k: config.Key) -> u32 {
	K :: config.Key
	switch k {
	case .None:                  return 0
	case .A ..= .Z:              return 0x41 + u32(k) - u32(K.A)
	case .Num0 ..= .Num9:        return 0x30 + u32(k) - u32(K.Num0)
	case .F1 ..= .F24:           return 0x70 + u32(k) - u32(K.F1)
	case .Numpad0 ..= .Numpad9:  return 0x60 + u32(k) - u32(K.Numpad0)
	case .Space:            return 0x20
	case .Tab:              return 0x09
	case .Enter:            return 0x0D
	case .Escape:           return 0x1B
	case .Backspace:        return 0x08
	case .Insert:           return 0x2D
	case .Delete:           return 0x2E
	case .Home:             return 0x24
	case .End:              return 0x23
	case .Page_Up:          return 0x21
	case .Page_Down:        return 0x22
	case .Left:             return 0x25
	case .Up:               return 0x26
	case .Right:            return 0x27
	case .Down:             return 0x28
	case .Pause:            return 0x13
	case .Scroll_Lock:      return 0x91
	case .Print_Screen:     return 0x2C
	case .Minus:            return 0xBD
	case .Equals:           return 0xBB
	case .Comma:            return 0xBC
	case .Period:           return 0xBE
	case .Slash:            return 0xBF
	case .Backslash:        return 0xDC
	case .Semicolon:        return 0xBA
	case .Quote:            return 0xDE
	case .Left_Bracket:     return 0xDB
	case .Right_Bracket:    return 0xDD
	case .Grave:            return 0xC0
	case .Media_Play_Pause: return 0xB3
	case .Media_Next:       return 0xB0
	case .Media_Prev:       return 0xB1
	case .Media_Stop:       return 0xB2
	case .Volume_Mute:      return 0xAD
	case .Volume_Down:      return 0xAE
	case .Volume_Up:        return 0xAF
	}
	return 0
}
