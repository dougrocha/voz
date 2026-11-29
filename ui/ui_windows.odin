package ui

import "base:runtime"
import "core:time"
import "core:unicode/utf16"
import win "core:sys/windows"

import "../audio"
import "../config"
import "../shared"

WM_APP_TRAY        :: win.WM_APP + 1
WM_APP_DEVICE_LOST :: win.WM_APP + 2
WM_APP_SHOW        :: win.WM_APP + 3

@(private) TIMER_METER     :: 1
@(private) TIMER_SAVE      :: 2
@(private) TIMER_RETRY     :: 3
@(private) TIMER_DEVCHANGE :: 4
@(private) TIMER_HEALTH    :: 5
@(private) TIMER_RELOAD    :: 6
@(private) TIMER_PTT       :: 7

@(private) METER_MS     :: 33
@(private) SAVE_MS      :: 1000 // debounce after the last edit
@(private) DEVCHANGE_MS :: 500  // WM_DEVICECHANGE arrives in bursts
@(private) RETRY_MS     :: 2000 // device missing: try to reopen
@(private) RETRY_MAX    :: 30   // fast tries, then RETRY_SLOW_MS until audio opens
@(private) RETRY_SLOW_MS :: 30_000
@(private) HEALTH_MS    :: 60_000 // off screen: the only way to notice a stream that stopped without telling us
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
@(private) NIF_SHOWTIP          :: 0x80
@(private) NIN_KEYSELECT        :: win.NIN_SELECT | 1
@(private) DBT_DEVNODES_CHANGED :: 0x0007
@(private) IDI_APPLICATION      :: 32512
@(private) IDC_ARROW            :: 32512
@(private) IDC_SIZENS           :: 32645
@(private) HTCLIENT             :: 1
@(private) HTCAPTION            :: 2
@(private) DWMWA_USE_IMMERSIVE_DARK_MODE   :: 20
@(private) DWMWA_WINDOW_CORNER_PREFERENCE  :: 33
@(private) DWMWCP_ROUND                    :: 2

foreign import user32 "system:User32.lib"
@(private, default_calling_convention = "system")
foreign user32 {
	SetCursor :: proc(hCursor: win.HCURSOR) -> win.HCURSOR ---
}

App :: struct {
	hinst:     win.HINSTANCE,
	hwnd:      win.HWND,
	tray:      win.NOTIFYICONDATAW,
	tip_state: u8, // what the tray tooltip shows; see tray_state
	dpi:       u32,
	visible:   bool,
	taskbar_created: u32, // re-add the tray icon when Explorer restarts
	mouse_leave_armed: bool,
	last_click:     time.Tick, // double-click detection
	last_click_at:  [2]f32,

	mem_dc:    win.HDC,
	dib:       win.HBITMAP,
	canvas:    Canvas,
	gc:        Glyph_Cache,
	fonts:     Fonts,
	ui:        Ui,
	panel:     Panel,
	last_tick: time.Tick,
	cursor_arrow, cursor_ns: win.HCURSOR,

	cfg:       config.Config,
	cfg_path:  config.Path,     // empty if %APPDATA% couldn't be resolved: never saves
	cfg_disk:  config.Config,   // what voz.toml holds as far as voz knows: last read or written
	watch_dir: config.Path,
	watch_name: []u16,         // "voz.toml", into cfg_path
	watch_handle: win.HANDLE,
	devices:   audio.Device_List,
	capture_names:  [audio.MAX_DEVICES + 1]string,
	playback_names: [audio.MAX_DEVICES + 1]string,
	open_capture:   config.Name, // what the engine has open right now
	open_playback:  config.Name,
	monitor_names:  [audio.MAX_DEVICES + 1]string,
	open_monitor:   config.Name, // the monitor device open right now, if any
	monitor_losses: int,         // monitor streams that died since the user last acted; caps reopening
	monitor_buf:    [320]u8,     // monitor page status line
	monitor_len:    int,
	monitor_kind:   Status_Kind,
	engine:    ^audio.Engine,
	exchange:  ^shared.Param_Exchange,
	meters:    ^shared.Meters,
	save_pending: bool,
	retries_left: int,
	retry_armed:  bool,
	status_buf:   [96]u8,
	notice_buf:   [128]u8, // a warning shown while audio is fine, e.g. a shortcut that is taken
	notice_len:   int,
	hotkey_taken: [config.Hotkey_Action]bool,
	hotkeys_paused: bool, // unregistered while the panel captures a new shortcut
	muted:        bool,   // the Mute switch. Not saved: voz never starts silent by surprise.
	ptt_held:     bool,   // push-to-talk key down
	status_len:   int,
	status_kind:  Status_Kind,
	ctx:       runtime.Context,
}

@(private) g_app: ^App // the one window; wnd_proc has no other way in

@(private) STYLE :: win.WS_OVERLAPPED | win.WS_CAPTION | win.WS_SYSMENU | win.WS_MINIMIZEBOX

ui_init :: proc(app: ^App, show: bool) -> bool {
	g_app = app
	app.ctx = context
	app.hinst = win.HINSTANCE(win.GetModuleHandleW(nil))
	panel_init(&app.panel)
	app.cursor_arrow = win.LoadCursorW(nil, cast(win.wstring)win.MAKEINTRESOURCEW(IDC_ARROW))
	app.cursor_ns    = win.LoadCursorW(nil, cast(win.wstring)win.MAKEINTRESOURCEW(IDC_SIZENS))

	class_name: win.wstring = "voz"
	wc := win.WNDCLASSEXW{
		cbSize        = size_of(win.WNDCLASSEXW),
		lpfnWndProc   = wnd_proc,
		hInstance     = app.hinst,
		hIcon         = load_icon(app, win.SM_CXICON),
		hIconSm       = load_icon(app, win.SM_CXSMICON),
		hCursor       = app.cursor_arrow,
		lpszClassName = class_name,
	}
	if win.RegisterClassExW(&wc) == 0 do return false

	app.hwnd = win.CreateWindowExW(0, class_name, "voz", STYLE,
		win.CW_USEDEFAULT, win.CW_USEDEFAULT, PANEL_W, PANEL_H, nil, nil, app.hinst, nil)
	if app.hwnd == nil do return false
	app.dpi = win.GetDpiForWindow(app.hwnd)
	app.ui = {c = &app.canvas, gc = &app.gc, f = &app.fonts, mx = -1, my = -1}
	apply_dpi(app)
	theme_load(app)

	app.taskbar_created = win.RegisterWindowMessageW("TaskbarCreated")
	tray_add(app, wc.hIconSm)
	app.cfg_disk = app.cfg
	hotkeys_register(app)
	publish(app) // before audio starts: push-to-talk starts muted
	tray_tip(app)
	autostart_apply(app)
	reload_watch(app)

	if !reconcile(app) do retry_arm(app)

	if show do show_window(app, true)
	else do off_screen(app)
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

// Stops audio and flushes a pending save. The tray icon goes in WM_DESTROY.
ui_shutdown :: proc(app: ^App) {
	audio.monitor_stop(app.engine)
	audio.engine_stop(app.engine)
	save_now(app)
	dib_destroy(app)
}

// Window procedure

@(private)
wnd_proc :: proc "system" (hwnd: win.HWND, msg: u32, wp: win.WPARAM, lp: win.LPARAM) -> win.LRESULT {
	app := g_app
	if app == nil || app.hwnd == nil do return win.DefWindowProcW(hwnd, msg, wp, lp)
	context = app.ctx
	ui := &app.ui

	switch msg {
	case win.WM_PAINT:
		ps: win.PAINTSTRUCT
		hdc := win.BeginPaint(hwnd, &ps)
		r := ps.rcPaint
		if app.mem_dc != nil {
			win.BitBlt(hdc, r.left, r.top, r.right - r.left, r.bottom - r.top, app.mem_dc, r.left, r.top, win.SRCCOPY)
		}
		win.EndPaint(hwnd, &ps)
		return 0

	case win.WM_ERASEBKGND:
		return 1

	case win.WM_NCCALCSIZE:
		// No system frame or caption: the client area is the whole window and voz draws its
		// own title bar. DWM still gives the window its shadow and (Win11) rounded corners.
		if wp != 0 do return 0

	case win.WM_NCHITTEST:
		pt := win.POINT{win.GET_X_LPARAM(lp), win.GET_Y_LPARAM(lp)}
		win.ScreenToClient(hwnd, &pt)
		if app.panel.popup == .None && panel_caption_hit(f32(pt.x) / ui.s, f32(pt.y) / ui.s) do return HTCAPTION
		return HTCLIENT

	case win.WM_MOUSEMOVE:
		if !app.mouse_leave_armed {
			tme := win.TRACKMOUSEEVENT{cbSize = size_of(win.TRACKMOUSEEVENT), dwFlags = win.TME_LEAVE, hwndTrack = hwnd}
			app.mouse_leave_armed = bool(win.TrackMouseEvent(&tme))
		}
		mouse_at(app, f32(win.GET_X_LPARAM(lp)), f32(win.GET_Y_LPARAM(lp)))
		render(app, false)
		return 0

	case win.WM_MOUSELEAVE:
		app.mouse_leave_armed = false
		if !ui.down { ui.mx, ui.my = -1, -1; render(app, false) }
		return 0

	case win.WM_LBUTTONDOWN:
		win.SetCapture(hwnd)
		mouse_at(app, f32(win.GET_X_LPARAM(lp)), f32(win.GET_Y_LPARAM(lp)))
		ui.down, ui.pressed = true, true
		// A second press within 500 ms near the first is a double-click.
		now := time.tick_now()
		near := abs(ui.mx - app.last_click_at.x) < 4 && abs(ui.my - app.last_click_at.y) < 4
		ui.double = near && app.last_click._nsec != 0 && time.tick_diff(app.last_click, now) < 500 * time.Millisecond
		app.last_click, app.last_click_at = ui.double ? {} : now, {ui.mx, ui.my}
		render(app, false)
		return 0

	case win.WM_LBUTTONUP:
		win.ReleaseCapture()
		mouse_at(app, f32(win.GET_X_LPARAM(lp)), f32(win.GET_Y_LPARAM(lp)))
		ui.down, ui.released = false, true
		render(app, false)
		return 0

	case win.WM_CAPTURECHANGED:
		if ui.down { ui.down, ui.released = false, true; render(app, false) }
		return 0

	case win.WM_MOUSEWHEEL:
		pt := win.POINT{win.GET_X_LPARAM(lp), win.GET_Y_LPARAM(lp)}
		win.ScreenToClient(hwnd, &pt)
		mouse_at(app, f32(pt.x), f32(pt.y))
		ui.wheel = f32(win.GET_WHEEL_DELTA_WPARAM(wp)) / 120
		render(app, false)
		return 0

	case win.WM_SETCURSOR:
		if win.LOWORD(lp) == HTCLIENT {
			SetCursor(ui.cursor == .Resize_NS ? app.cursor_ns : app.cursor_arrow)
			return 1
		}

	case win.WM_KEYDOWN, win.WM_SYSKEYDOWN, win.WM_KEYUP, win.WM_SYSKEYUP:
		if app.panel.capturing {
			key := vk_key(u32(wp))
			down := msg == win.WM_KEYDOWN || msg == win.WM_SYSKEYDOWN
			if !down && key != .Print_Screen do key = .None // Print Screen sends only a key up
			ui.key, ui.mods = key, mods_held()
			render(app, false)
			return 0 // swallowed: Alt and F10 must not open the system menu
		}
		if msg == win.WM_KEYDOWN && wp == win.VK_ESCAPE {
			if panel_escape(&app.panel) do render(app, false)
			else do show_window(app, false)
			return 0
		}

	case win.WM_SYSCHAR:
		if app.panel.capturing do return 0 // no beep for Alt+letter

	case win.WM_KILLFOCUS:
		if app.panel.capturing {
			app.panel.capturing = false
			render(app, false)
			capture_sync(app)
		}

	case win.WM_TIMER:
		switch wp {
		case TIMER_METER:
			render(app, true)
			check_stream(app)
		case TIMER_SAVE:
			win.KillTimer(hwnd, TIMER_SAVE)
			save_now(app)
		case TIMER_DEVCHANGE:
			win.KillTimer(hwnd, TIMER_DEVCHANGE)
			app.monitor_losses = 0 // hardware changed: worth trying the monitor again
			if !reconcile(app) do retry_arm(app)
			render(app, false)
		case TIMER_RETRY:
			if !reconcile(app) {
				app.retries_left -= 1
				if app.retries_left == 0 do win.SetTimer(hwnd, TIMER_RETRY, RETRY_SLOW_MS, nil)
			}
			render(app, false)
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
			render(app, false)
		} else if mon_lost {
			audio.engine_enumerate(app.engine, &app.devices)
			reconcile_monitor(app)
			render(app, false)
		}
		return 0

	case win.WM_DEVICECHANGE:
		// Hardware added/removed, or the default device changed. Event driven: free while idle.
		if wp == DBT_DEVNODES_CHANGED do win.SetTimer(hwnd, TIMER_DEVCHANGE, DEVCHANGE_MS, nil)
		return 1

	case WM_APP_SHOW:
		show_window(app, true)
		return 0

	case WM_APP_RELOAD:
		win.SetTimer(hwnd, TIMER_RELOAD, RELOAD_MS, nil)
		return 0

	case win.WM_HOTKEY:
		action := int(wp) - 1
		if action >= 0 && action < len(config.Hotkey_Action) do hotkey_action(app, config.Hotkey_Action(action))
		return 0

	case win.WM_SETTINGCHANGE:
		// Light/dark switch arrives as "ImmersiveColorSet".
		if lp != 0 && wstr_is((win.wstring)(rawptr(uintptr(lp))), "ImmersiveColorSet") {
			theme_load(app)
			render(app, false)
		}

	case win.WM_ENDSESSION:
		if wp != 0 do save_now(app) // logoff/shutdown inside the save debounce
		return 0

	case win.WM_SYSCOMMAND:
		if wp & 0xFFF0 == win.SC_MINIMIZE { show_window(app, false); return 0 }

	case win.WM_CLOSE:
		if app.cfg.close_quits do win.DestroyWindow(hwnd)
		else do show_window(app, false)
		return 0

	case win.WM_SIZE:
		if app.visible {
			if wp == win.SIZE_MINIMIZED do off_screen(app)
			else if app.dib == nil do on_screen(app)
		}
		return 0

	case win.WM_DPICHANGED:
		app.dpi = u32(win.HIWORD(wp))
		r := (^win.RECT)(uintptr(lp))
		win.SetWindowPos(hwnd, nil, r.left, r.top, r.right - r.left, r.bottom - r.top, win.SWP_NOZORDER | win.SWP_NOACTIVATE)
		apply_dpi(app)
		if app.dib != nil { dib_create(app); render(app, false) } // on screen: re-make the pixels at the new size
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

@(private)
mouse_at :: proc(app: ^App, x, y: f32) {
	app.ui.mx, app.ui.my = x / app.ui.s, y / app.ui.s
}

@(private)
render :: proc(app: ^App, meter_tick: bool) {
	if app.canvas.px == nil do return
	m := Panel_Model{
		params = &app.cfg.params,
		status = string(app.status_buf[:app.status_len]),
		status_kind = app.status_kind,
		notice = string(app.notice_buf[:app.notice_len]),
		hotkeys = app.cfg.hotkeys,
		hotkey_taken = app.hotkey_taken,
		muted = app.muted,
		ptt = ptt_mode(app),
		talking = app.ptt_held,
	}
	m.capture, m.capture_sel = device_names(app, true)
	m.playback, m.playback_sel = device_names(app, false)
	m.monitor = {
		on = &app.cfg.monitor.on, volume_db = &app.cfg.monitor.volume_db,
		status = string(app.monitor_buf[:app.monitor_len]), status_kind = app.monitor_kind,
	}
	m.monitor.devices, m.monitor.sel = monitor_names(app)
	m.close_to_tray = !app.cfg.close_quits
	m.start_with_windows = app.cfg.start_with_windows
	m.autostart_allowed = config.AUTOSTART_ALLOWED
	if meter_tick {
		now := time.tick_now()
		m.dt = f32(time.duration_seconds(time.tick_diff(app.last_tick, now)))
		app.last_tick = now
		m.stats, m.stats_new = shared.meters_load(app.meters), true
		if app.panel.popup == .None && app.ui.active == 0 do app.canvas.clip = panel_meter_clip(&app.ui)
		else do canvas_full_clip(&app.canvas) // a popup or drag may overlap the meter
	} else {
		canvas_full_clip(&app.canvas)
	}

	res := panel_frame(&app.ui, &app.panel, &m)
	c := app.canvas.clip
	rect := win.RECT{c.x0, c.y0, c.x1, c.y1}
	win.InvalidateRect(app.hwnd, &rect, false)

	if res.minimize do show_window(app, false)
	if res.close do win.PostMessageW(app.hwnd, win.WM_CLOSE, 0, 0)
	if res.params do params_changed(app)
	if res.mute do set_mute(app, !app.muted)
	if res.close_to_tray_flip { app.cfg.close_quits = !app.cfg.close_quits; arm_save(app); render(app, false) }
	if res.autostart_flip { set_autostart(app, !app.cfg.start_with_windows); render(app, false) }
	if res.hotkey_set {
		config.hotkey_assign(&app.cfg.hotkeys, res.hotkey_action, res.hotkey)
		arm_save(app)
	}
	capture_sync(app, res.hotkey_set)
	if res.capture >= 0 || res.playback >= 0 {
		if res.capture >= 0 do config.name_set(&app.cfg.devices.capture, res.capture == 0 ? "" : m.capture[res.capture])
		if res.playback >= 0 do config.name_set(&app.cfg.devices.playback, res.playback == 0 ? "" : m.playback[res.playback])
		if !reconcile(app) do retry_arm(app)
		arm_save(app)
		render(app, false)
	}
	if res.monitor || res.monitor_dev >= 0 {
		if res.monitor_dev >= 0 do config.name_set(&app.cfg.monitor.device, res.monitor_dev == 0 ? "" : m.monitor.devices[res.monitor_dev])
		app.monitor_losses = 0
		reconcile_monitor(app)
		arm_save(app)
		render(app, false)
	}
}

// Every output except VB-Cable inputs: monitoring into the cable would double the voice in calls.
@(private)
monitor_names :: proc(app: ^App) -> (names: []string, sel: int) {
	d := &app.devices
	app.monitor_names[0] = "Default"
	n := 1
	for &dev in d.playback[:d.playback_count] {
		if audio.is_cable_input(audio.device_name(&dev)) do continue
		app.monitor_names[n] = audio.device_name(&dev)
		n += 1
	}
	names = app.monitor_names[:n]
	saved := config.name_string(&app.cfg.monitor.device)
	if len(saved) > 0 do for name, i in names[1:] do if name == saved do sel = i + 1
	return
}

@(private)
device_names :: proc(app: ^App, capture: bool) -> (names: []string, sel: int) {
	d := &app.devices
	saved: string
	if capture {
		app.capture_names[0] = "Default"
		for &dev, i in d.capture[:d.capture_count] do app.capture_names[i + 1] = audio.device_name(&dev)
		names = app.capture_names[:d.capture_count + 1]
		saved = config.name_string(&app.cfg.devices.capture)
	} else {
		app.playback_names[0] = "VB-Cable (auto)"
		for &dev, i in d.playback[:d.playback_count] do app.playback_names[i + 1] = audio.device_name(&dev)
		names = app.playback_names[:d.playback_count + 1]
		saved = config.name_string(&app.cfg.devices.playback)
	}
	if len(saved) > 0 do for n, i in names[1:] do if n == saved do sel = i + 1
	return
}

@(private)
apply_dpi :: proc(app: ^App) {
	s := f32(app.dpi) / 96
	app.ui.s = s
	fonts_init(&app.fonts, s)
	glyph_cache_reset(&app.gc)

	// No frame (WM_NCCALCSIZE), so the window is exactly the panel. SWP_FRAMECHANGED makes
	// Windows re-ask WM_NCCALCSIZE after creation.
	w, h := i32(PANEL_W * s + 0.5), i32(PANEL_H * s + 0.5)
	win.SetWindowPos(app.hwnd, nil, 0, 0, w, h, win.SWP_NOZORDER | win.SWP_NOMOVE | win.SWP_NOACTIVATE | win.SWP_FRAMECHANGED)
}

@(private)
dib_create :: proc(app: ^App) {
	dib_destroy(app)
	w, h := i32(PANEL_W * app.ui.s + 0.5), i32(PANEL_H * app.ui.s + 0.5)
	bmi := win.BITMAPINFO{bmiHeader = {
		biSize = size_of(win.BITMAPINFOHEADER), biWidth = w, biHeight = -h, // top-down
		biPlanes = 1, biBitCount = 32, biCompression = win.BI_RGB,
	}}
	bits: rawptr
	app.dib = win.CreateDIBSection(nil, &bmi, win.DIB_RGB_COLORS, &bits, nil, 0)
	if app.dib == nil do return
	app.mem_dc = win.CreateCompatibleDC(nil)
	win.SelectObject(app.mem_dc, win.HGDIOBJ(app.dib))
	app.canvas = {px = ([^]u32)(bits), w = w, h = h}
	canvas_full_clip(&app.canvas)
}

@(private)
dib_destroy :: proc(app: ^App) {
	if app.mem_dc != nil do win.DeleteDC(app.mem_dc)
	if app.dib != nil do win.DeleteObject(win.HGDIOBJ(app.dib))
	app.mem_dc, app.dib = nil, nil
	app.canvas = {}
}

@(private)
theme_load :: proc(app: ^App) {
	light: u32 = 1
	size := u32(size_of(u32))
	win.RegGetValueW(win.HKEY_CURRENT_USER, `Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`,
		"AppsUseLightTheme", win.RRF_RT_REG_DWORD, nil, &light, &size)
	dark := light == 0
	app.ui.th = theme_make(dark)

	b := win.BOOL(dark)
	win.DwmSetWindowAttribute(app.hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &b, size_of(b))
	corner := u32(DWMWCP_ROUND) // Win11; ignored before
	win.DwmSetWindowAttribute(app.hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner, size_of(corner))
}

// Win+D minimizes without WM_SYSCOMMAND.
@(private)
window_shown :: proc(app: ^App) -> bool {
	return app.visible && !win.IsIconic(app.hwnd)
}

@(private)
show_window :: proc(app: ^App, show: bool) {
	app.visible = show
	if show {
		if !audio.engine_running(app.engine) && !reconcile(app) do retry_arm(app)
		on_screen(app)
		win.ShowWindow(app.hwnd, win.SW_RESTORE)
		win.SetForegroundWindow(app.hwnd)
	} else {
		off_screen(app)
		win.ShowWindow(app.hwnd, win.SW_HIDE)
		app.panel.popup = .None
		app.panel.capturing = false
		capture_sync(app)
	}
}

// On screen: pixels and the meter timer. Off screen (tray, or minimized, which Win+D does without
// WM_SYSCOMMAND): neither, just the slow health check.
@(private)
on_screen :: proc(app: ^App) {
	win.KillTimer(app.hwnd, TIMER_HEALTH)
	if app.dib == nil do dib_create(app)
	shared.meters_reset(app.meters)
	app.last_tick = time.tick_now()
	render(app, false)
	win.SetTimer(app.hwnd, TIMER_METER, METER_MS, nil)
}

@(private)
off_screen :: proc(app: ^App) {
	win.KillTimer(app.hwnd, TIMER_METER)
	dib_destroy(app)
	win.SetTimer(app.hwnd, TIMER_HEALTH, HEALTH_MS, nil)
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
	play := playback_target(app)
	if play == nil {
		audio.engine_stop(app.engine)
		app.open_capture.len, app.open_playback.len = 0, 0
		saved := config.name_string(&app.cfg.devices.playback)
		status(app, saved == "" ? "VB-Cable not found. Install it, or pick an output." : "Output device not connected.", .Error)
		return false
	}
	cap := capture_target(app)
	if cap == nil {
		audio.engine_stop(app.engine)
		app.open_capture.len, app.open_playback.len = 0, 0
		status(app, "No microphone found.", .Error)
		return false
	}
	cap_name := audio.device_name(cap)
	if audio.engine_running(app.engine) &&
	   config.name_string(&app.open_playback) == audio.device_name(play) &&
	   config.name_string(&app.open_capture) == cap_name {
		return true
	}

	ok := audio.engine_start(app.engine, &cap.id, &play.id, audio.DEFAULT_PERIOD_FRAMES)
	if ok {
		config.name_set(&app.open_capture, cap_name)
		config.name_set(&app.open_playback, audio.device_name(play))
		send_buf: [160]u8
		pn := copy(send_buf[:], "Sending to ")
		play_name := audio.device_name(play)
		pn += copy(send_buf[pn:], audio.is_cable_input(play_name) ? "VB-Cable" : device_short(play_name))
		status(app, string(send_buf[:pn]), .Ok)
	} else {
		app.open_capture.len, app.open_playback.len = 0, 0
		status(app, "Couldn't open the audio devices.", .Error)
	}
	return ok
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
		monitor_status(app, len(why) > 0 ? .Warn : .Ok, why)
	} else {
		monitor_status(app, .Ok, "On")
	}
}

// The device to monitor on, or nil and why not ("" when monitoring is simply off).
@(private)
monitor_target :: proc(app: ^App) -> (dev: ^audio.Device_Info, why: string) {
	mc := &app.cfg.monitor
	if !mc.on do return nil, ""
	if !audio.engine_running(app.engine) do return nil, "Waiting for audio."
	d := &app.devices
	devs := d.playback[:d.playback_count]
	saved := config.name_string(&mc.device)
	dev = len(saved) > 0 ? audio.device_find(devs, saved) : audio.device_default(devs)
	if dev == nil do return nil, len(saved) > 0 ? "Not connected." : "No output device."
	name := audio.device_name(dev)
	if audio.is_cable_input(name) do return nil, "Monitor is VB-Cable: calls would hear it."
	if name == config.name_string(&app.open_playback) do return nil, "That's voz's own output."
	return dev, ""
}

// The monitor stream died (unplugged, disabled, format change): stop it; the caller reconciles.
@(private)
monitor_lost :: proc(app: ^App) {
	audio.monitor_stop(app.engine)
	app.open_monitor.len = 0
	app.monitor_losses += 1
}

@(private)
monitor_status :: proc(app: ^App, kind: Status_Kind, parts: ..string) {
	n := 0
	for s in parts do n += copy(app.monitor_buf[n:], s)
	app.monitor_len, app.monitor_kind = n, kind
}

@(private)
params_changed :: proc(app: ^App) {
	publish(app)
	tray_tip(app)
	arm_save(app)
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
	render(app, false)
}

// Shortcuts are unregistered while the panel captures one and registered again after, or
// when a binding changed.
@(private)
capture_sync :: proc(app: ^App, changed := false) {
	if app.panel.capturing {
		if !app.hotkeys_paused do hotkeys_pause(app)
	} else if app.hotkeys_paused || changed {
		hotkeys_register(app)
		publish(app)
		tray_tip(app)
		render(app, false)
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
		render(app, false)
	}
	if app.retry_armed || audio.engine_running(app.engine) do return
	if !reconcile(app) do retry_arm(app)
	render(app, false)
}

@(private)
status :: proc(app: ^App, s: string, kind: Status_Kind) {
	app.status_len = copy(app.status_buf[:], s)
	app.status_kind = kind
}

@(private)
arm_save :: proc(app: ^App) {
	app.save_pending = true
	win.SetTimer(app.hwnd, TIMER_SAVE, SAVE_MS, nil) // re-arming resets the countdown
}

@(private)
save_now :: proc(app: ^App) {
	if app.save_pending && app.cfg_path[0] != 0 && config.config_save(&app.cfg_path, &app.cfg) do app.cfg_disk = app.cfg
	app.save_pending = false
}

// Tray

@(private)
load_icon :: proc(app: ^App, metric: i32) -> win.HICON {
	sz := win.GetSystemMetricsForDpi(metric, win.GetDpiForSystem())
	icon := win.HICON(win.LoadImageW(app.hinst, cast(win.wstring)win.MAKEINTRESOURCEW(ICON_ID), win.IMAGE_ICON, sz, sz, 0))
	if icon == nil do icon = win.LoadIconW(nil, cast(win.wstring)win.MAKEINTRESOURCEW(IDI_APPLICATION))
	return icon
}

@(private)
tray_add :: proc(app: ^App, icon: win.HICON) {
	t := &app.tray
	t.cbSize           = size_of(win.NOTIFYICONDATAW)
	t.hWnd             = app.hwnd
	t.uID              = TRAY_ID
	t.uFlags           = win.NIF_MESSAGE | win.NIF_ICON | win.NIF_TIP | NIF_SHOWTIP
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
	PARTS :: [3]string{"bypassed", "muted", "push-to-talk"}
	parts := PARTS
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
	app.cfg.params.bypass = on
	params_changed(app)
	render(app, false)
}

// Hotkeys: bindings come from config (none by default); see hotkey_windows.odin.

@(private)
hotkey_action :: proc(app: ^App, action: config.Hotkey_Action) {
	switch action {
	case .Toggle_Bypass: set_bypass(app, !app.cfg.params.bypass)
	case .Toggle_Mute:   set_mute(app, !app.muted)
	case .Push_To_Talk:  ptt_press(app)
	}
}

@(private)
wstr_is :: proc(w: win.wstring, s: string) -> bool {
	p := ([^]u16)(rawptr(w))
	i := 0
	for ch in transmute([]u8)s {
		if p[i] != u16(ch) do return false
		i += 1
	}
	return p[i] == 0
}
