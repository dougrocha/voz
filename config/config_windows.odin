package config

import win "core:sys/windows"

// File IO through Win32 directly (core:os is in flux). Paths are UTF-16, NUL terminated.

PATH_MAX :: 512

Path :: [PATH_MAX]u16

@(private) KF_FLAG_DEFAULT :: 0

// %APPDATA%\voz\voz.toml, or voz.toml in VOZ_CONFIG_DIR when that is set, to try things without
// touching your own settings. Creates the directory. Returns false if the path doesn't fit.
config_path :: proc(out: ^Path) -> bool {
	n := int(win.GetEnvironmentVariableW("VOZ_CONFIG_DIR", win.LPWSTR(&out[0]), PATH_MAX))
	if n >= PATH_MAX do return false
	put :: proc(out: ^Path, n: ^int, s: []u16) -> bool {
		if n^ + len(s) >= PATH_MAX do return false
		copy(out[n^:], s)
		n^ += len(s)
		return true
	}
	if n == 0 {
		appdata: win.LPWSTR
		rfid := win.FOLDERID_RoamingAppData
		if win.SHGetKnownFolderPath(&rfid, KF_FLAG_DEFAULT, nil, &appdata) != 0 do return false
		defer win.CoTaskMemFree(appdata)
		src := ([^]u16)(appdata)
		l := 0
		for src[l] != 0 do l += 1
		if !put(out, &n, src[:l]) || !put(out, &n, win.L("\\voz")[:4]) do return false
	}
	out[n] = 0
	win.CreateDirectoryW(win.wstring(&out[0]), nil) // fails harmlessly if it exists
	ok := put(out, &n, win.L("\\voz.toml")[:9])
	out[n] = 0
	return ok
}

// Applies the file at path onto out, with no migration. ok is false if it is missing or
// unreadable; found is false if nothing in it was a setting.
config_read :: proc(path: ^Path, out: ^Config) -> (ok, found: bool) {
	h := win.CreateFileW(win.wstring(&path[0]), win.GENERIC_READ, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, nil,
		win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, nil)
	if h == win.INVALID_HANDLE_VALUE do return
	defer win.CloseHandle(h)

	buf: [MAX_FILE]u8
	got: win.DWORD
	if !win.ReadFile(h, &buf[0], MAX_FILE, &got, nil) || got == MAX_FILE do return
	return true, config_parse(string(buf[:got]), out)
}

// True only when there is no file at path, not when there is one that can't be opened.
config_missing :: proc(path: ^Path) -> bool {
	if win.GetFileAttributesW(win.wstring(&path[0])) != win.INVALID_FILE_ATTRIBUTES do return false
	err := win.GetLastError()
	return err == win.ERROR_FILE_NOT_FOUND || err == win.ERROR_PATH_NOT_FOUND
}

// Writes voz.toml.tmp then renames over voz.toml, so a crash never leaves a torn file.
config_save :: proc(path: ^Path, c: ^Config) -> bool {
	buf: [MAX_FILE]u8
	n := config_format(c, buf[:])
	tmp, fits := path_tmp(path)
	if n < 0 || !fits do return false

	h := win.CreateFileW(win.wstring(&tmp[0]), win.GENERIC_WRITE, 0, nil,
		win.CREATE_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil)
	if h == win.INVALID_HANDLE_VALUE do return false
	wrote: win.DWORD
	// Flushed, or a power cut can leave the renamed file empty.
	ok := win.WriteFile(h, &buf[0], win.DWORD(n), &wrote, nil) && int(wrote) == n && win.FlushFileBuffers(h)
	win.CloseHandle(h)
	if !ok do return false
	return bool(win.MoveFileExW(win.wstring(&tmp[0]), win.wstring(&path[0]), win.MOVEFILE_REPLACE_EXISTING))
}
