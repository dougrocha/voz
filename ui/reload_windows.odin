package voz_ui

import win "core:sys/windows"

import "../config"

// Picks up edits to voz.toml while voz runs. A thread blocks in ReadDirectoryChangesW on the
// settings folder (no wakeups while nothing changes) and posts WM_APP_RELOAD; the window
// debounces that and re-reads the file.

WM_APP_RELOAD :: win.WM_APP + 4

@(private) RELOAD_MS :: 200 // editors save in several steps

// Starts the watcher. Without a settings path (or if the folder can't be opened) nothing is watched.
@(private)
reload_watch :: proc(app: ^App) {
	if app.cfg_path[0] == 0 do return
	n := 0
	for app.cfg_path[n] != 0 do n += 1
	for n > 0 && app.cfg_path[n - 1] != '\\' do n -= 1
	if n == 0 do return
	copy(app.watch_dir[:], app.cfg_path[:n])
	app.watch_name = app.cfg_path[n:]
	app.watch_dir[n] = 0

	h := win.CreateFileW(win.wstring(&app.watch_dir[0]), win.FILE_LIST_DIRECTORY,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, nil,
		win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS, nil)
	if h == win.INVALID_HANDLE_VALUE do return
	app.watch_handle = h
	thread := win.CreateThread(nil, 0, watch_thread, app, 0, nil)
	if thread != nil do win.CloseHandle(thread) // runs until the process exits
}

@(private)
watch_thread :: proc "system" (param: rawptr) -> win.DWORD {
	app := (^App)(param)
	buf: [4096]u8 // DWORD aligned: it's the first local
	for {
		got: win.DWORD
		if !win.ReadDirectoryChangesW(app.watch_handle, &buf[0], len(buf), false,
			win.FILE_NOTIFY_CHANGE_LAST_WRITE | win.FILE_NOTIFY_CHANGE_FILE_NAME, &got, nil, nil) {
			return 0
		}
		if got == 0 { // overflowed: something changed, so check
			win.PostMessageW(app.hwnd, WM_APP_RELOAD, 0, 0)
			continue
		}
		off := 0
		for {
			info := (^win.FILE_NOTIFY_INFORMATION)(&buf[off])
			name := ([^]u16)(&info.FileName[0])[:info.FileNameLength / 2]
			if names_equal(name, app.watch_name) {
				win.PostMessageW(app.hwnd, WM_APP_RELOAD, 0, 0)
				break
			}
			if info.NextEntryOffset == 0 do break
			off += int(info.NextEntryOffset)
		}
	}
}

// Case-insensitive for ASCII; name has no NUL, want ends at one.
@(private)
names_equal :: proc "contextless" (name, want: []u16) -> bool {
	i := 0
	for ; i < len(name); i += 1 {
		if i >= len(want) do return false
		a, b := name[i], want[i]
		if a >= 'A' && a <= 'Z' do a += 32
		if b >= 'A' && b <= 'Z' do b += 32
		if a != b do return false
	}
	return i < len(want) && want[i] == 0
}

// Applies voz.toml if it differs from what voz last wrote or read. The file wins over a
// change in the panel that hasn't been saved yet. Keys missing from the file get defaults.
@(private)
reload_now :: proc(app: ^App) {
	fresh := config.config_default()
	// Deleted, emptied or garbled: keep what we have. Defaults would drop push to talk and open the mic.
	if ok, found := config.config_read(&app.cfg_path, &fresh); !ok || !found do return
	if fresh == app.cfg_disk do return                      // our own save, or nothing changed
	app.cfg_disk = fresh

	old := app.cfg
	app.cfg = fresh
	win.KillTimer(app.hwnd, TIMER_SAVE)
	app.save_pending = false

	if old.hotkeys != fresh.hotkeys && !app.hotkeys_paused do hotkeys_register(app) // else when the capture ends
	publish(app)
	tray_tip(app)
	if old.devices != fresh.devices && !reconcile(app) do retry_arm(app)
	if old.monitor != fresh.monitor {
		app.monitor_losses = 0
		reconcile_monitor(app)
	}
	if old.start_with_windows != fresh.start_with_windows do autostart_apply(app)
	repaint(app)
}
