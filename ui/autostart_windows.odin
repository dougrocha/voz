package voz_ui

import win "core:sys/windows"

import "../config"

@(private) RUN_KEY   :: `Software\Microsoft\Windows\CurrentVersion\Run`
@(private) RUN_VALUE :: "voz"
@(private) TRAY_ARG  :: "--tray"

foreign import advapi32 "system:Advapi32.lib"
@(private, default_calling_convention = "system")
foreign advapi32 {
	RegDeleteKeyValueW :: proc(hKey: win.HKEY, lpSubKey: win.LPCWSTR, lpValueName: win.LPCWSTR) -> win.LSTATUS ---
}

// The Run entry launches voz with this flag, so a login start goes straight to the tray.
launched_to_tray :: proc() -> bool {
	_, found := arg_find(TRAY_ARG)
	return found
}

// What follows flag on the command line.
@(private)
arg_find :: proc(flag: string) -> (rest: []u16, found: bool) {
	cmd := ([^]u16)(win.GetCommandLineW())
	n := 0
	for cmd[n] != 0 do n += 1
	line := cmd[:n]
	for i in 0 ..= len(line) - len(flag) {
		match := true
		for c, j in transmute([]u8)flag do if line[i + j] != u16(c) { match = false; break }
		if match do return line[i + len(flag):], true
	}
	return nil, false
}

// Makes the HKCU Run entry match cfg.start_with_windows: written with this exe's current path
// (so a moved voz.exe re-registers on its next start), or removed.
@(private)
autostart_apply :: proc(app: ^App) {
	when !config.AUTOSTART_ALLOWED do return
	else {
		if !app.cfg.start_with_windows {
			RegDeleteKeyValueW(win.HKEY_CURRENT_USER, RUN_KEY, RUN_VALUE)
			return
		}
		cmd: [win.MAX_PATH + len(TRAY_ARG) + 4]u16
		cmd[0] = '"'
		n := int(win.GetModuleFileNameW(nil, &cmd[1], win.MAX_PATH))
		if n == 0 || n >= win.MAX_PATH do return
		i := 1 + n
		for c in transmute([]u8)string("\" " + TRAY_ARG) { cmd[i] = u16(c); i += 1 }
		cmd[i] = 0
		win.RegSetKeyValueW(win.HKEY_CURRENT_USER, RUN_KEY, RUN_VALUE, win.REG_SZ, &cmd[0], u32((i + 1) * size_of(u16)))
	}
}

@(private)
set_autostart :: proc(app: ^App, on: bool) {
	when !config.AUTOSTART_ALLOWED do return
	app.cfg.start_with_windows = on
	autostart_apply(app)
	arm_save(app)
}
