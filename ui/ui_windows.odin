package voz_ui

import "base:runtime"
import "core:sync"
import "core:unicode/utf16"
import win "core:sys/windows"

import "../audio"
import "../config"
import "../shared"

WM_APP_TRAY        :: win.WM_APP + 1
WM_APP_DEVICE_LOST :: win.WM_APP + 2
WM_APP_SHOW        :: win.WM_APP + 3

@(private) TIMER_SAVE      :: 2
@(private) TIMER_RETRY     :: 3
@(private) TIMER_DEVCHANGE :: 4
@(private) TIMER_HEALTH    :: 5
@(private) TIMER_RELOAD    :: 6
@(private) TIMER_PTT       :: 7

@(private) SAVE_MS      :: 1000 // debounce after the last edit
@(private) SAVE_RETRY_MS :: 5000 // the file couldn't be written, e.g. another program holds it
@(private) DEVCHANGE_MS :: 500  // WM_DEVICECHANGE arrives in bursts
@(private) RETRY_MS     :: 2000 // device missing: try to reopen
@(private) RETRY_MAX    :: 30   // fast tries, then RETRY_SLOW_MS until audio opens
@(private) RETRY_SLOW_MS :: 30_000
@(private) HEALTH_MS       :: 60_000 // hidden: the only way to notice a stream that stopped without telling us
@(private) HEALTH_SHOWN_MS :: 500
@(private) PTT_POLL_MS  :: 20     // key-up check, only while push-to-talk is held

@(private) TRAY_ID :: 1
@(private) ICON_ID :: 1 // resources.rc

@(private) MENU_SHOW   :: 1
@(private) MENU_BYPASS :: 2
@(private) MENU_QUIT   :: 3
@(private) MENU_AUTOSTART :: 4
@(private) MENU_MUTE   :: 5

// Missing from core:sys/windows.
@(private) NOTIFYICON_VERSION_4 :: 4
@(private) NIN_KEYSELECT        :: win.NIN_SELECT | 1
@(private) DBT_DEVNODES_CHANGED :: 0x0007
@(private) IDI_APPLICATION      :: 32512

App :: struct {
	hinst:     win.HINSTANCE,
	hwnd:      win.HWND, // never shown: owns the tray icon, shortcuts, timers and device news
	link:        ^Link,      // shared with the window process
	link_handle: win.HANDLE,
	job:         win.HANDLE,
	view_process, view_wait: win.HANDLE, // nil while there is no window
	view_pid:    u32,
	tray:      win.NOTIFYICONDATAW,
	tip_state: u8, // what the tray tooltip shows; see tray_state
	taskbar_created: u32, // re-add the tray icon when Explorer restarts

	using state: State, // what the window shows; repaint sends it

	cfg_path:  config.Path,     // empty if %APPDATA% couldn't be resolved: never saves
	cfg_disk:  config.Config,   // what the config file holds as far as voz knows: last read or written
	watch_dir: config.Path,
	watch_name: []u16,         // "config", into cfg_path
	watch_handle: win.HANDLE,
	open_capture:   config.Name, // what the engine has open right now
	open_playback:  config.Name,
	open_monitor:   config.Name, // the monitor device open right now, if any
	monitor_losses: int,         // monitor streams that died since the user last acted; caps reopening
	engine:    ^audio.Engine,
	exchange:  ^shared.Param_Exchange,
	save_pending: bool,
	retries_left: int,
	retry_armed:  bool,
	hotkeys_paused: bool, // unregistered while the window records a new one; see hotkeys_sync
	ctx:       runtime.Context,
}

@(private) g_app: ^App // the one App; wnd_proc has no other way in

ui_init :: proc(app: ^App, show: bool) -> bool {
	g_app = app
	app.ctx = context
	app.hinst = win.HINSTANCE(win.GetModuleHandleW(nil))

	class_name: win.wstring = "voz"
	wc := win.WNDCLASSEXW{
		cbSize        = size_of(win.WNDCLASSEXW),
		lpfnWndProc   = wnd_proc,
		hInstance     = app.hinst,
		lpszClassName = class_name,
	}
	if win.RegisterClassExW(&wc) == 0 do return false

	// Top-level, not message-only: those get no broadcasts (taskbar restarts, device changes, logoff).
	app.hwnd = win.CreateWindowExW(win.WS_EX_TOOLWINDOW, class_name, "voz", win.WS_POPUP, 0, 0, 0, 0, nil, nil, app.hinst, nil)
	if app.hwnd == nil do return false

	app.taskbar_created = win.RegisterWindowMessageW("TaskbarCreated")
	tray_add(app, load_icon(win.SM_CXSMICON))
	app.cfg_disk = app.cfg
	hotkeys_register(app)
	publish(app) // before audio starts: push-to-talk starts muted
	tray_tip(app)
	autostart_apply(app)
	reload_watch(app)

	if !reconcile(app) do retry_arm(app)

	if show do show_window(app, true)
	else do health_timer(app)
	return true
}

// GetMessageW loop; returns the exit code.
ui_run :: proc(app: ^App) -> int {
	msg: win.MSG
	for {
		r := win.GetMessageW(&msg, nil, 0, 0)
		if r == 0 do return int(msg.wParam)
		if r < 0 do return 1
		win.TranslateMessage(&msg)
		win.DispatchMessageW(&msg)
	}
}

// Stops audio and flushes a pending save. The tray icon goes in WM_DESTROY, the window with the process.
ui_shutdown :: proc(app: ^App) {
	audio.monitor_stop(app.engine)
	audio.engine_stop(app.engine)
	save_now(app)
}

// Window procedure

@(private)
wnd_proc :: proc "system" (hwnd: win.HWND, msg: u32, wp: win.WPARAM, lp: win.LPARAM) -> win.LRESULT {
	app := g_app
	if app == nil || app.hwnd == nil do return win.DefWindowProcW(hwnd, msg, wp, lp)
	context = app.ctx

	switch msg {
	case win.WM_TIMER:
		switch wp {
		case TIMER_SAVE:
			win.KillTimer(hwnd, TIMER_SAVE)
			save_now(app)
		case TIMER_DEVCHANGE:
			win.KillTimer(hwnd, TIMER_DEVCHANGE)
			app.monitor_losses = 0 // hardware changed: worth trying the monitor again
			if !reconcile(app) do retry_arm(app)
			repaint(app)
		case TIMER_RETRY:
			if !reconcile(app) {
				app.retries_left -= 1
				if app.retries_left == 0 do win.SetTimer(hwnd, TIMER_RETRY, RETRY_SLOW_MS, nil)
			}
			repaint(app)
		case TIMER_HEALTH:
			check_stream(app)
		case TIMER_RELOAD:
			win.KillTimer(hwnd, TIMER_RELOAD)
			reload_now(app)
		case TIMER_PTT:
			ptt_poll(app)
		}
		return 0

	case WM_APP_TRAY:
		switch u32(win.LOWORD(lp)) {
		case win.NIN_SELECT, NIN_KEYSELECT: show_window(app, !window_shown(app))
		case win.WM_CONTEXTMENU:            tray_menu(app, i32(i16(win.LOWORD(wp))), i32(i16(win.HIWORD(wp))))
		}
		return 0

	case WM_APP_DEVICE_LOST:
		mon_lost := audio.monitor_state(app.engine) == .Device_Lost
		if mon_lost do monitor_lost(app)
		if audio.engine_state(app.engine) == .Device_Lost {
			audio.engine_stop(app.engine)
			if !reconcile(app) do retry_arm(app)
			repaint(app)
		} else if mon_lost {
			audio.engine_enumerate(app.engine, &app.devices)
			reconcile_monitor(app)
			repaint(app)
		}
		return 0

	case win.WM_DEVICECHANGE:
		// Hardware added/removed, or the default device changed. Event driven: free while idle.
		if wp == DBT_DEVNODES_CHANGED do win.SetTimer(hwnd, TIMER_DEVCHANGE, DEVCHANGE_MS, nil)
		return 1

	case win.WM_COPYDATA:
		e, ok := edit_from(app, win.HWND(uintptr(wp)), lp)
		if ok do edit_apply(app, &e)
		return win.LRESULT(ok)

	case WM_APP_VIEW_GONE:
		view_gone(app)
		return 0

	case WM_APP_RECORDING:
		hotkeys_sync(app)
		return 0

	case WM_APP_SHOW:
		show_window(app, true)
		return 0

	case WM_APP_RELOAD:
		win.SetTimer(hwnd, TIMER_RELOAD, RELOAD_MS, nil)
		if app.save_pending do arm_save(app) // read the file before writing over it
		return 0

	case win.WM_HOTKEY:
		switch config.Hotkey_Action(wp - 1) { // registered as action + 1
		case .Toggle_Bypass: set_bypass(app, !app.cfg.params.bypass)
		case .Toggle_Mute:   set_mute(app, !app.muted)
		case .Push_To_Talk:  ptt_press(app)
		}
		return 0

	case win.WM_ENDSESSION:
		if wp != 0 do save_now(app) // logoff/shutdown inside the save debounce
		return 0

	case win.WM_CLOSE:
		close_window(app)
		return 0

	case win.WM_DESTROY:
		win.Shell_NotifyIconW(win.NIM_DELETE, &app.tray) // while the hwnd still identifies it
		win.PostQuitMessage(0)
		return 0

	case:
		if msg == app.taskbar_created && msg != 0 {
			win.Shell_NotifyIconW(win.NIM_ADD, &app.tray)
			win.Shell_NotifyIconW(win.NIM_SETVERSION, &app.tray)
			return 0
		}
	}
	return win.DefWindowProcW(hwnd, msg, wp, lp)
}

// Does what the user asked for in the window.
@(private)
edit_apply :: proc(app: ^App, e: ^Edit) {
	now := app.cfg
	config.config_merge(&now, &e.was, &e.now)
	if now != app.cfg do settings_edit(app, now)
	if e.now_muted != e.was_muted do set_mute(app, e.now_muted)
	if e.open_config && app.cfg_path[0] != 0 {
		// Nothing writes the file until a setting changes.
		if win.GetFileAttributesW(cstring16(&app.cfg_path[0])) == win.INVALID_FILE_ATTRIBUTES {
			app.save_pending = true
			save_now(app)
		}
		// In Notepad: Windows has no default app for a file without an extension.
		quoted: [config.PATH_MAX + 2]u16
		quoted[0] = '"'
		n := 1
		for ch in app.cfg_path {
			if ch == 0 do break
			quoted[n] = ch
			n += 1
		}
		quoted[n] = '"'
		win.ShellExecuteW(nil, win.L("open"), win.L("notepad.exe"), cstring16(&quoted[0]), nil, win.SW_SHOWNORMAL)
	}
	// Last: closing can end voz.
	if e.hide do show_window(app, false)
	if e.close do close_window(app)
}

// Takes new settings and does all that follows from what changed, whether it came from the window,
// the tray, a shortcut or the config file.
@(private)
settings_set :: proc(app: ^App, now: config.Config) {
	old := app.cfg
	app.cfg = now
	hotkeys_sync(app, old.hotkeys != now.hotkeys)
	publish(app)
	tray_tip(app)
	if old.devices != now.devices && !reconcile(app) do retry_arm(app)
	if old.monitor != now.monitor {
		app.monitor_losses = 0
		reconcile_monitor(app)
	}
	if old.start_with_windows != now.start_with_windows do autostart_apply(app)
	repaint(app)
}

// The same, for a change that the config file doesn't have yet.
@(private)
settings_edit :: proc(app: ^App, now: config.Config) {
	settings_set(app, now)
	arm_save(app)
}

// Closing hides voz to the tray, unless the user wants it to quit.
@(private)
close_window :: proc(app: ^App) {
	if app.cfg.close_quits do win.DestroyWindow(app.hwnd)
	else do show_window(app, false)
}

@(private)
show_window :: proc(app: ^App, show: bool) {
	app.visible = show
	hotkeys_sync(app)
	if show {
		app.front += 1
		if !audio.engine_running(app.engine) && !reconcile(app) do retry_arm(app)
		if app.view_process != nil {
			AllowSetForegroundWindow(app.view_pid)
			repaint(app)
		} else if !view_start(app) {
			app.visible = false
			view_failed()
		}
	} else {
		repaint(app)
	}
	health_timer(app)
}

@(private)
health_timer :: proc(app: ^App) {
	win.SetTimer(app.hwnd, TIMER_HEALTH, app.visible ? HEALTH_SHOWN_MS : HEALTH_MS, nil)
}

// Devices

// Saved mic if connected, else the Windows default, else the first mic (a mic fallback is
// harmless). The list never holds a VB-Cable output, so when Windows' default mic is one, this
// picks a real mic instead of letting the system default loop voz's output back in.
@(private)
capture_target :: proc(app: ^App) -> ^audio.Device_Info {
	d := &app.devices
	devs := d.capture[:d.capture_count]
	if dev := audio.device_find(devs, config.name_string(&app.cfg.devices.capture)); dev != nil do return dev
	if dev := audio.device_default(devs); dev != nil do return dev
	return len(devs) > 0 ? &devs[0] : nil
}

// Saved output, or the first VB-Cable input when none is saved. Never the default output:
// that's usually speakers, and mic into speakers howls.
@(private)
playback_target :: proc(app: ^App) -> ^audio.Device_Info {
	d := &app.devices
	devs := d.playback[:d.playback_count]
	if name := config.name_string(&app.cfg.devices.playback); len(name) > 0 do return audio.device_find(devs, name)
	for &dev in devs do if audio.is_cable_input(audio.device_name(&dev)) do return &dev
	return nil
}

// Make the open devices match the wanted ones. Restarts only on a mismatch or a dead device.
@(private)
reconcile :: proc(app: ^App) -> bool {
	ok := reconcile_open(app)
	reconcile_monitor(app)
	if ok && app.retry_armed { // audio is back, by whichever path: stop retrying
		win.KillTimer(app.hwnd, TIMER_RETRY)
		app.retry_armed = false
	}
	return ok
}

@(private)
reconcile_open :: proc(app: ^App) -> bool {
	audio.engine_enumerate(app.engine, &app.devices)
	play, cap := playback_target(app), capture_target(app)
	problem := ""
	if play == nil {
		problem = app.cfg.devices.playback.len == 0 ? "VB-Cable not found. Install it, or pick an output." : "Output device not connected."
	} else if cap == nil {
		problem = "No microphone found."
	} else {
		if audio.engine_running(app.engine) &&
		   config.name_string(&app.open_playback) == audio.device_name(play) &&
		   config.name_string(&app.open_capture) == audio.device_name(cap) {
			return true
		}
		if !audio.engine_start(app.engine, &cap.id, &play.id, audio.DEFAULT_PERIOD_FRAMES) do problem = "Couldn't open the audio devices."
	}
	if problem != "" {
		audio.engine_stop(app.engine)
		app.open_capture.len, app.open_playback.len = 0, 0
		line_set(&app.status, problem)
		app.status_kind = .Error
		return false
	}
	config.name_set(&app.open_capture, audio.device_name(cap))
	config.name_set(&app.open_playback, audio.device_name(play))
	play_name := audio.device_name(play)
	sent := audio.is_cable_input(play_name) ? "VB-Cable" : device_short(play_name)
	buf: [160]u8
	n := copy(buf[:], "Sending to ")
	n += copy(buf[n:], sent)
	line_set(&app.status, string(buf[:n]))
	app.status_kind = .Ok
	return true
}

@(private) MONITOR_LOSS_MAX :: 3 // reopen after this many dead streams only once something changes

// Monitor device on a second output. Runs only while the main engine does, never on VB-Cable
// or on voz's own output, and never at the cost of the main path: every failure here just
// stops the monitor and leaves a note on the Monitor page. Uses the last enumeration.
@(private)
reconcile_monitor :: proc(app: ^App) {
	e := app.engine
	audio.monitor_set_volume(e, app.cfg.monitor.volume_db)
	dev, why := monitor_target(app)
	if dev != nil && !(audio.monitor_running(e) && config.name_string(&app.open_monitor) == audio.device_name(dev)) {
		if app.monitor_losses >= MONITOR_LOSS_MAX {
			dev, why = nil, "Keeps dropping out. Pick it again."
		} else if audio.monitor_start(e, &dev.id) {
			config.name_set(&app.open_monitor, audio.device_name(dev))
		} else {
			dev, why = nil, "Couldn't open it."
		}
	}
	if dev == nil {
		audio.monitor_stop(e)
		app.open_monitor.len = 0
		line_set(&app.monitor_text, why)
		app.monitor_kind = len(why) > 0 ? .Warn : .Ok
	} else {
		line_set(&app.monitor_text, "On")
		app.monitor_kind = .Ok
	}
}

// The device to monitor on, or nil and why not ("" when monitoring is simply off).
@(private)
monitor_target :: proc(app: ^App) -> (dev: ^audio.Device_Info, why: string) {
	mc := &app.cfg.monitor
	if !mc.on do return nil, ""
	if !audio.engine_running(app.engine) do return nil, "Waiting for audio"
	d := &app.devices
	devs := d.playback[:d.playback_count]
	saved := config.name_string(&mc.device)
	dev = len(saved) > 0 ? audio.device_find(devs, saved) : audio.device_default(devs)
	if dev == nil do return nil, len(saved) > 0 ? "Not connected" : "No output device"
	name := audio.device_name(dev)
	if audio.is_cable_input(name) do return nil, "Paused: monitor is VB-Cable, calls would hear you"
	if name == config.name_string(&app.open_playback) do return nil, "That's voz's own output"
	return dev, ""
}

// The monitor stream died (unplugged, disabled, format change): stop it; the caller reconciles.
@(private)
monitor_lost :: proc(app: ^App) {
	audio.monitor_stop(app.engine)
	app.open_monitor.len = 0
	app.monitor_losses += 1
}

// Sends the params to the audio thread, with mute from the switch and push-to-talk.
// Mute wins: holding push-to-talk doesn't unmute the Mute switch.
@(private)
publish :: proc(app: ^App) {
	p := app.cfg.params
	p.mute = app.muted || (ptt_mode(app) && !app.ptt_held)
	shared.exchange_publish(app.exchange, p)
}

@(private)
set_mute :: proc(app: ^App, on: bool) {
	app.muted = on
	publish(app)
	tray_tip(app)
	repaint(app)
}

// Shortcuts are unregistered while a window on screen records one, and registered again after, or
// when a binding changed.
@(private)
hotkeys_sync :: proc(app: ^App, changed := false) {
	if app.visible && sync.atomic_load(&app.link.live.recording) {
		if !app.hotkeys_paused do hotkeys_pause(app)
	} else if app.hotkeys_paused || changed {
		hotkeys_register(app)
		publish(app)
		tray_tip(app)
		repaint(app)
	}
}

@(private)
retry_arm :: proc(app: ^App) {
	app.retries_left = RETRY_MAX
	app.retry_armed = true
	win.SetTimer(app.hwnd, TIMER_RETRY, RETRY_MS, nil)
}

// Audio should be playing but isn't (it never opened, or the stream stopped): reopen, or keep retrying.
@(private)
check_stream :: proc(app: ^App) {
	if app.open_monitor.len > 0 && !audio.monitor_running(app.engine) {
		monitor_lost(app)
		audio.engine_enumerate(app.engine, &app.devices)
		reconcile_monitor(app)
		repaint(app)
	}
	if app.retry_armed || audio.engine_running(app.engine) do return
	if !reconcile(app) do retry_arm(app)
	repaint(app)
}

@(private)
arm_save :: proc(app: ^App) {
	app.save_pending = true
	win.SetTimer(app.hwnd, TIMER_SAVE, SAVE_MS, nil) // re-arming resets the countdown
}

@(private)
save_now :: proc(app: ^App) {
	if !app.save_pending || app.cfg_path[0] == 0 do return
	if config.config_save(&app.cfg_path, &app.cfg) {
		app.cfg_disk = app.cfg
		app.save_pending = false
	} else {
		win.SetTimer(app.hwnd, TIMER_SAVE, SAVE_RETRY_MS, nil)
	}
}

// Tray

@(private)
load_icon :: proc(metric: i32) -> win.HICON {
	sz := win.GetSystemMetricsForDpi(metric, win.GetDpiForSystem())
	icon := win.HICON(win.LoadImageW(win.HINSTANCE(win.GetModuleHandleW(nil)), cast(win.wstring)win.MAKEINTRESOURCEW(ICON_ID), win.IMAGE_ICON, sz, sz, 0))
	if icon == nil do icon = win.LoadIconW(nil, cast(win.wstring)win.MAKEINTRESOURCEW(IDI_APPLICATION))
	return icon
}

@(private)
tray_add :: proc(app: ^App, icon: win.HICON) {
	t := &app.tray
	t.cbSize           = size_of(win.NOTIFYICONDATAW)
	t.hWnd             = app.hwnd
	t.uID              = TRAY_ID
	t.uFlags           = win.NIF_MESSAGE | win.NIF_ICON | win.NIF_TIP | win.NIF_SHOWTIP
	t.uCallbackMessage = WM_APP_TRAY
	t.hIcon            = icon
	t.uVersion         = NOTIFYICON_VERSION_4
	tray_tip_text(app)
	win.Shell_NotifyIconW(win.NIM_ADD, t)
	win.Shell_NotifyIconW(win.NIM_SETVERSION, t)
}

@(private)
tray_tip :: proc(app: ^App) {
	if tray_state(app) == app.tip_state do return
	tray_tip_text(app)
	win.Shell_NotifyIconW(win.NIM_MODIFY, &app.tray)
}

// Bit 0 bypassed, 1 muted, 2 push-to-talk. A push-to-talk press doesn't change the tooltip.
@(private)
tray_state :: proc(app: ^App) -> u8 {
	return u8(app.cfg.params.bypass) | u8(app.muted) << 1 | u8(ptt_mode(app)) << 2
}

@(private)
tray_tip_text :: proc(app: ^App) {
	app.tip_state = tray_state(app)
	parts := [3]string{"bypassed", "muted", "push-to-talk"}
	buf: [64]u8
	n := copy(buf[:], "voz")
	sep := " ("
	for part, i in parts {
		if app.tip_state & (1 << uint(i)) == 0 do continue
		n += copy(buf[n:], sep)
		n += copy(buf[n:], part)
		sep = ", "
	}
	if app.tip_state != 0 do n += copy(buf[n:], ")")
	w := utf16.encode_string(app.tray.szTip[:len(app.tray.szTip) - 1], string(buf[:n]))
	app.tray.szTip[w] = 0
}

@(private)
tray_menu :: proc(app: ^App, x, y: i32) {
	m := win.CreatePopupMenu()
	defer win.DestroyMenu(m)
	shown := window_shown(app)
	win.AppendMenuW(m, win.MF_STRING, MENU_SHOW, shown ? "Hide" : "Show")
	win.AppendMenuW(m, win.MF_STRING | (app.muted ? win.MF_CHECKED : 0), MENU_MUTE, "Mute")
	win.AppendMenuW(m, win.MF_STRING | (app.cfg.params.bypass ? win.MF_CHECKED : 0), MENU_BYPASS, "Bypass")
	win.AppendMenuW(m, win.MF_SEPARATOR, 0, nil)
	when config.AUTOSTART_ALLOWED {
		win.AppendMenuW(m, win.MF_STRING | (app.cfg.start_with_windows ? win.MF_CHECKED : 0), MENU_AUTOSTART, "Start with Windows")
	} else {
		win.AppendMenuW(m, win.MF_STRING | win.MF_GRAYED, MENU_AUTOSTART, "Start with Windows (release builds only)")
	}
	win.AppendMenuW(m, win.MF_SEPARATOR, 0, nil)
	win.AppendMenuW(m, win.MF_STRING, MENU_QUIT, "Quit")

	win.SetForegroundWindow(app.hwnd) // otherwise the menu won't close on outside click
	cmd := win.TrackPopupMenu(m, win.TPM_RIGHTBUTTON | win.TPM_RETURNCMD | win.TPM_NONOTIFY | win.TPM_BOTTOMALIGN, x, y, 0, app.hwnd, nil)
	win.PostMessageW(app.hwnd, win.WM_NULL, 0, 0)

	switch cmd {
	case MENU_SHOW:   show_window(app, !shown)
	case MENU_BYPASS: set_bypass(app, !app.cfg.params.bypass)
	case MENU_MUTE:   set_mute(app, !app.muted)
	case MENU_QUIT:   win.DestroyWindow(app.hwnd)
	case MENU_AUTOSTART: set_autostart(app, !app.cfg.start_with_windows)
	}
}

@(private)
set_bypass :: proc(app: ^App, on: bool) {
	now := app.cfg
	now.params.bypass = on
	settings_edit(app, now)
}
