package config

import "core:strings"

// Global shortcuts, written as text: "Ctrl+Shift+B", "Alt+F9", "MediaPlayPause", "" = unbound.
// Keys and modifiers are platform neutral; each host maps them to its own codes.

Hotkey_Action :: enum u8 { Toggle_Bypass, Toggle_Mute, Push_To_Talk }

Hotkey_Mod :: enum u8 { Ctrl, Shift, Alt, Super } // Super: the Windows / Cmd key

Hotkey_Mods :: bit_set[Hotkey_Mod; u8]

Hotkey :: struct {
	mods: Hotkey_Mods,
	key:  Key, // .None = unbound
}

Key :: enum u8 {
	None,
	A, B, C, D, E, F, G, H, I, J, K, L, M, N, O, P, Q, R, S, T, U, V, W, X, Y, Z,
	Num0, Num1, Num2, Num3, Num4, Num5, Num6, Num7, Num8, Num9,
	F1, F2, F3, F4, F5, F6, F7, F8, F9, F10, F11, F12,
	F13, F14, F15, F16, F17, F18, F19, F20, F21, F22, F23, F24,
	Numpad0, Numpad1, Numpad2, Numpad3, Numpad4, Numpad5, Numpad6, Numpad7, Numpad8, Numpad9,
	Space, Tab, Enter, Escape, Backspace, Insert, Delete, Home, End, Page_Up, Page_Down,
	Left, Right, Up, Down, Pause, Scroll_Lock, Print_Screen,
	Minus, Equals, Comma, Period, Slash, Backslash, Semicolon, Quote, Left_Bracket, Right_Bracket, Grave,
	Media_Play_Pause, Media_Next, Media_Prev, Media_Stop, Volume_Mute, Volume_Up, Volume_Down,
}

// How each key is written. Parsing ignores case.
@(rodata)
KEY_NAMES := [Key]string{
	.None = "",
	.A = "A", .B = "B", .C = "C", .D = "D", .E = "E", .F = "F", .G = "G", .H = "H", .I = "I",
	.J = "J", .K = "K", .L = "L", .M = "M", .N = "N", .O = "O", .P = "P", .Q = "Q", .R = "R",
	.S = "S", .T = "T", .U = "U", .V = "V", .W = "W", .X = "X", .Y = "Y", .Z = "Z",
	.Num0 = "0", .Num1 = "1", .Num2 = "2", .Num3 = "3", .Num4 = "4",
	.Num5 = "5", .Num6 = "6", .Num7 = "7", .Num8 = "8", .Num9 = "9",
	.F1 = "F1", .F2 = "F2", .F3 = "F3", .F4 = "F4", .F5 = "F5", .F6 = "F6",
	.F7 = "F7", .F8 = "F8", .F9 = "F9", .F10 = "F10", .F11 = "F11", .F12 = "F12",
	.F13 = "F13", .F14 = "F14", .F15 = "F15", .F16 = "F16", .F17 = "F17", .F18 = "F18",
	.F19 = "F19", .F20 = "F20", .F21 = "F21", .F22 = "F22", .F23 = "F23", .F24 = "F24",
	.Numpad0 = "Numpad0", .Numpad1 = "Numpad1", .Numpad2 = "Numpad2", .Numpad3 = "Numpad3",
	.Numpad4 = "Numpad4", .Numpad5 = "Numpad5", .Numpad6 = "Numpad6", .Numpad7 = "Numpad7",
	.Numpad8 = "Numpad8", .Numpad9 = "Numpad9",
	.Space = "Space", .Tab = "Tab", .Enter = "Enter", .Escape = "Escape", .Backspace = "Backspace",
	.Insert = "Insert", .Delete = "Delete", .Home = "Home", .End = "End",
	.Page_Up = "PageUp", .Page_Down = "PageDown",
	.Left = "Left", .Right = "Right", .Up = "Up", .Down = "Down",
	.Pause = "Pause", .Scroll_Lock = "ScrollLock", .Print_Screen = "PrintScreen",
	.Minus = "Minus", .Equals = "Equals", .Comma = "Comma", .Period = "Period", .Slash = "Slash",
	.Backslash = "Backslash", .Semicolon = "Semicolon", .Quote = "Quote",
	.Left_Bracket = "LeftBracket", .Right_Bracket = "RightBracket", .Grave = "Grave",
	.Media_Play_Pause = "MediaPlayPause", .Media_Next = "MediaNext", .Media_Prev = "MediaPrev",
	.Media_Stop = "MediaStop", .Volume_Mute = "VolumeMute", .Volume_Up = "VolumeUp",
	.Volume_Down = "VolumeDown",
}

@(rodata)
MOD_NAMES := [Hotkey_Mod]string{.Ctrl = "Ctrl", .Shift = "Shift", .Alt = "Alt", .Super = "Super"}

// "ctrl + shift + b" -> {Ctrl, Shift}, B. Also takes Control, Option (Alt), Win / Cmd / Meta
// (Super). "" is unbound. ok is false for an unknown name, no key, or two keys.
hotkey_parse :: proc(s: string) -> (hk: Hotkey, ok: bool) {
	if len(strings.trim_space(s)) == 0 do return {}, true
	rest := s
	for part in strings.split_iterator(&rest, "+") {
		p := strings.trim_space(part)
		if mod, is_mod := mod_find(p); is_mod {
			hk.mods += {mod}
			continue
		}
		if hk.key != .None do return {}, false
		found := false
		for name, k in KEY_NAMES {
			if k != .None && strings.equal_fold(name, p) { hk.key, found = k, true; break }
		}
		if !found do return {}, false
	}
	return hk, hk.key != .None
}

@(private)
mod_find :: proc(p: string) -> (Hotkey_Mod, bool) {
	switch {
	case strings.equal_fold(p, "ctrl"), strings.equal_fold(p, "control"):
		return .Ctrl, true
	case strings.equal_fold(p, "shift"):
		return .Shift, true
	case strings.equal_fold(p, "alt"), strings.equal_fold(p, "option"):
		return .Alt, true
	case strings.equal_fold(p, "super"), strings.equal_fold(p, "win"), strings.equal_fold(p, "cmd"), strings.equal_fold(p, "meta"):
		return .Super, true
	}
	return .Ctrl, false
}

// Writes "Ctrl+Shift+B" into buf ("" if unbound).
hotkey_format :: proc(hk: Hotkey, buf: []u8) -> string {
	if hk.key == .None do return ""
	n := 0
	for mod in Hotkey_Mod {
		if mod not_in hk.mods do continue
		n += copy(buf[n:], MOD_NAMES[mod])
		n += copy(buf[n:], "+")
	}
	n += copy(buf[n:], KEY_NAMES[hk.key])
	return string(buf[:n])
}

// Whether hk may be a global shortcut. A key that types (letters, digits, punctuation, Space,
// Enter, arrows, ...) needs Ctrl, Alt or Super, or every other app would lose it; Shift alone
// isn't enough (Shift+A is a capital A). F-keys, media keys, Pause, Scroll Lock, Print Screen
// and Insert may be bare. Alt+F4, Alt+Tab, Alt+Esc and Ctrl+Esc belong to the desktop.
hotkey_bindable :: proc "contextless" (hk: Hotkey) -> bool {
	if hk.mods == {.Alt} && (hk.key == .F4 || hk.key == .Tab || hk.key == .Escape) do return false
	if hk.mods == {.Ctrl} && hk.key == .Escape do return false
	#partial switch hk.key {
	case .None:
		return false
	case .F1 ..= .F24, .Pause, .Scroll_Lock, .Print_Screen, .Insert,
	     .Media_Play_Pause, .Media_Next, .Media_Prev, .Media_Stop, .Volume_Mute, .Volume_Up, .Volume_Down:
		return true
	}
	return hk.mods - {.Shift} != {}
}

// Binds hk to action. Another action holding the same shortcut loses it.
hotkey_assign :: proc "contextless" (hotkeys: ^[Hotkey_Action]Hotkey, action: Hotkey_Action, hk: Hotkey) {
	if hk.key != .None do for &other, a in hotkeys do if a != action && other == hk do other = {}
	hotkeys[action] = hk
}
