package ui

import win "core:sys/windows"

import "../config"

@(private) MOD_ALT      :: 0x0001
@(private) MOD_CONTROL  :: 0x0002
@(private) MOD_SHIFT    :: 0x0004
@(private) MOD_WIN      :: 0x0008
@(private) MOD_NOREPEAT :: 0x4000

// Registers every bound shortcut. One another app already owns becomes the panel notice.
@(private)
hotkeys_register :: proc(app: ^App) {
	app.notice_len = 0
	for action in config.Hotkey_Action do win.UnregisterHotKey(app.hwnd, i32(action) + 1)
	for hk, action in app.cfg.hotkeys {
		vk := key_vk(hk.key)
		if vk == 0 do continue
		mods: u32 = MOD_NOREPEAT
		if .Ctrl in hk.mods do mods |= MOD_CONTROL
		if .Shift in hk.mods do mods |= MOD_SHIFT
		if .Alt in hk.mods do mods |= MOD_ALT
		if .Super in hk.mods do mods |= MOD_WIN
		if win.RegisterHotKey(app.hwnd, i32(action) + 1, mods, vk) do continue

		buf: [64]u8
		n := copy(app.notice_buf[:], "Shortcut ")
		n += copy(app.notice_buf[n:], config.hotkey_format(hk, buf[:]))
		n += copy(app.notice_buf[n:], " is taken by another app; change it in voz.toml.")
		app.notice_len = n
	}
}

// Windows virtual-key code, 0 for .None.
@(private)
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
