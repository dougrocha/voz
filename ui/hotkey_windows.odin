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
	#partial switch k {
	case .A ..= .Z:             return 0x41 + u32(k) - u32(K.A)
	case .Num0 ..= .Num9:       return 0x30 + u32(k) - u32(K.Num0)
	case .F1 ..= .F24:          return 0x70 + u32(k) - u32(K.F1)
	case .Numpad0 ..= .Numpad9: return 0x60 + u32(k) - u32(K.Numpad0)
	}
	return u32(KEY_VK[k])
}

// The keys outside those runs of consecutive codes.
@(private, rodata)
KEY_VK := #partial [config.Key]u8{
	.Space = 0x20, .Tab = 0x09, .Enter = 0x0D, .Escape = 0x1B, .Backspace = 0x08,
	.Insert = 0x2D, .Delete = 0x2E, .Home = 0x24, .End = 0x23, .Page_Up = 0x21, .Page_Down = 0x22,
	.Left = 0x25, .Up = 0x26, .Right = 0x27, .Down = 0x28,
	.Pause = 0x13, .Scroll_Lock = 0x91, .Print_Screen = 0x2C,
	.Minus = 0xBD, .Equals = 0xBB, .Comma = 0xBC, .Period = 0xBE, .Slash = 0xBF,
	.Backslash = 0xDC, .Semicolon = 0xBA, .Quote = 0xDE,
	.Left_Bracket = 0xDB, .Right_Bracket = 0xDD, .Grave = 0xC0,
	.Media_Play_Pause = 0xB3, .Media_Next = 0xB0, .Media_Prev = 0xB1, .Media_Stop = 0xB2,
	.Volume_Mute = 0xAD, .Volume_Down = 0xAE, .Volume_Up = 0xAF,
}
