package ui

import "base:runtime"
import "core:time"
import "core:unicode/utf16"
import win "core:sys/windows"

import "../audio"
import "../config"
import "../shared"

// Win32 host for the custom-drawn panel: one window, one DIB we render into, BitBlt on paint.
// The UI thread blocks in GetMessageW. Timers: meter (only while visible), save debounce,
// device-change debounce, bounded device retry. Hidden in the tray: no wakeups, no DIB.

WM_APP_TRAY        :: win.WM_APP + 1
WM_APP_DEVICE_LOST :: win.WM_APP + 2
WM_APP_SHOW        :: win.WM_APP + 3 // a second instance asks us to show the window

@(private) TIMER_METER     :: 1
@(private) TIMER_SAVE      :: 2
@(private) TIMER_RETRY     :: 3
@(private) TIMER_DEVCHANGE :: 4

@(private) METER_MS     :: 33   // ~30 Hz, only while visible
@(private) SAVE_MS      :: 1000 // debounce after the last edit
@(private) DEVCHANGE_MS :: 500  // WM_DEVICECHANGE arrives in bursts
@(private) RETRY_MS     :: 2000 // device missing: try to reopen
@(private) RETRY_MAX    :: 30   // then wait for a device change or the window opening

@(private) TRAY_ID :: 1
@(private) ICON_ID :: 1 // resources.rc

@(private) MENU_SHOW   :: 1
@(private) MENU_BYPASS :: 2
@(private) MENU_QUIT   :: 3

// Missing from core:sys/windows.
@(private) NOTIFYICON_VERSION_4 :: 4
@(private) NIF_SHOWTIP          :: 0x80
@(private) NIN_KEYSELECT        :: win.NIN_SELECT | 1
@(private) MOD_NOREPEAT         :: 0x4000
@(private) DBT_DEVNODES_CHANGED :: 0x0007
@(private) IDI_APPLICATION      :: 32512
@(private) IDC_ARROW            :: 32512
@(private) IDC_SIZENS           :: 32645
@(private) HTCLIENT             :: 1
@(private) WM_DWMCOLORIZATIONCOLORCHANGED :: 0x0320
@(private) DWMWA_USE_IMMERSIVE_DARK_MODE  :: 20
@(private) DWMWA_CAPTION_COLOR            :: 35
@(private) RRF_RT_REG_BINARY              :: 0x08

foreign import user32 "system:User32.lib"
@(private, default_calling_convention = "system")
foreign user32 {
	AdjustWindowRectExForDpi :: proc(lpRect: ^win.RECT, dwStyle: win.DWORD, bMenu: win.BOOL, dwExStyle: win.DWORD, dpi: win.UINT) -> win.BOOL ---
	SetCursor                :: proc(hCursor: win.HCURSOR) -> win.HCURSOR ---
}

@(private, rodata) FACES := [2]win.wstring{"Segoe UI Variable Text", "Segoe UI"}

App :: struct {
	hinst:     win.HINSTANCE,
	hwnd:      win.HWND,
	tray:      win.NOTIFYICONDATAW,
	tip_bypass: bool,     // what the tooltip shows; Explorer is only told when this changes
	dpi:       u32,
	visible:   bool,
	taskbar_created: u32, // re-add the tray icon when Explorer restarts
	tracking:  bool,      // TrackMouseEvent armed

	// Rendering. The DIB exists only while the window is visible.
	mem_dc:    win.HDC,
	dib:       win.HBITMAP,
	canvas:    Canvas,
	gc:        Glyph_Cache,
	fonts:     Fonts,
	ui:        Ui,
	panel:     Panel,
	last_tick: time.Tick,
	cursor_arrow, cursor_ns: win.HCURSOR,

	cfg:       config.Config,   // UI-owned copy of params
	cfg_path:  config.Path,     // empty if %APPDATA% couldn't be resolved: never saves
	devices:   audio.Device_List,
	capture_names:  [audio.MAX_DEVICES + 1]string, // views into devices; [0] = default/auto
	playback_names: [audio.MAX_DEVICES + 1]string,
	open_capture:   config.Name, // what the engine has open right now
	open_playback:  config.Name,
	engine:    ^audio.Engine,
	exchange:  ^shared.Param_Exchange,
	meters:    ^shared.Meters,
	save_pending: bool,
	retries_left: int,          // bounded device retry; 0 = timer off
	status_buf:   [96]u8,
	status_len:   int,
	status_kind:  Status_Kind,
	ctx:       runtime.Context, // context for wnd_proc (main may install a panic allocator)
}

@(private) g_app: ^App // the one window; wnd_proc has no other way in

@(private) STYLE :: win.WS_OVERLAPPED | win.WS_CAPTION | win.WS_SYSMENU | win.WS_MINIMIZEBOX

// Registers the class, creates the window + tray icon, opens the audio devices.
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
	hotkeys_register(app)

	if !reconcile(app) do retry_arm(app)

	if show do show_window(app, true)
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
	audio.engine_stop(app.engine)
	save_now(app)
	dib_destroy(app)
	font_destroy(&app.fonts.body); font_destroy(&app.fonts.strong); font_destroy(&app.fonts.caption)
	font_destroy(&app.fonts.small); font_destroy(&app.fonts.small_strong)
}

// ---------------------------------------------------------------------------
// Window procedure
// ---------------------------------------------------------------------------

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
		return 1 // the DIB covers the whole client area

	case win.WM_MOUSEMOVE:
		if !app.tracking {
			tme := win.TRACKMOUSEEVENT{cbSize = size_of(win.TRACKMOUSEEVENT), dwFlags = win.TME_LEAVE, hwndTrack = hwnd}
			app.tracking = bool(win.TrackMouseEvent(&tme))
		}
		mouse_at(app, f32(win.GET_X_LPARAM(lp)), f32(win.GET_Y_LPARAM(lp)))
		render(app, false)
		return 0

	case win.WM_MOUSELEAVE:
		app.tracking = false
		if !ui.down { ui.mx, ui.my = -1, -1; render(app, false) }
		return 0

	case win.WM_LBUTTONDOWN:
		win.SetCapture(hwnd)
		mouse_at(app, f32(win.GET_X_LPARAM(lp)), f32(win.GET_Y_LPARAM(lp)))
		ui.down, ui.pressed = true, true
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

	case win.WM_KEYDOWN:
		if wp == win.VK_ESCAPE {
			if panel_escape(&app.panel) do render(app, false)
			else do show_window(app, false)
			return 0
		}

	case win.WM_TIMER:
		switch wp {
		case TIMER_METER:
			render(app, true)
			// An unplugged explicit device can stop without any notification. We already pay
			// for this timer while visible, so check here instead of polling in the tray.
			if audio.engine_state(app.engine) == .Running && !audio.engine_running(app.engine) {
				if !reconcile(app) do retry_arm(app)
			}
		case TIMER_SAVE:
			win.KillTimer(hwnd, TIMER_SAVE)
			save_now(app)
		case TIMER_DEVCHANGE:
			win.KillTimer(hwnd, TIMER_DEVCHANGE)
			if !reconcile(app) do retry_arm(app)
			render(app, false)
		case TIMER_RETRY:
			app.retries_left -= 1
			if reconcile(app) do app.retries_left = 0
			if app.retries_left <= 0 do win.KillTimer(hwnd, TIMER_RETRY)
			render(app, false)
		}
		return 0

	case WM_APP_TRAY:
		switch u32(win.LOWORD(lp)) {
		case win.NIN_SELECT, NIN_KEYSELECT: show_window(app, !window_shown(app))
		case win.WM_CONTEXTMENU:            tray_menu(app, i32(i16(win.LOWORD(wp))), i32(i16(win.HIWORD(wp))))
		}
		return 0

	case WM_APP_DEVICE_LOST:
		if audio.engine_state(app.engine) == .Device_Lost {
			audio.engine_stop(app.engine)
			if !reconcile(app) do retry_arm(app)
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

	case WM_DWMCOLORIZATIONCOLORCHANGED:
		theme_load(app)
		render(app, false)

	case win.WM_ENDSESSION:
		if wp != 0 do save_now(app) // logoff/shutdown inside the save debounce
		return 0

	case win.WM_SYSCOMMAND:
		if wp & 0xFFF0 == win.SC_MINIMIZE { show_window(app, false); return 0 } // minimize = hide to tray

	case win.WM_CLOSE:
		if app.cfg.close_quits do win.DestroyWindow(hwnd) // exits, like Quit in the tray menu
		else do show_window(app, false)                // hides; quit lives in the tray menu
		return 0

	case win.WM_DPICHANGED:
		app.dpi = u32(win.HIWORD(wp))
		r := (^win.RECT)(uintptr(lp))
		win.SetWindowPos(hwnd, nil, r.left, r.top, r.right - r.left, r.bottom - r.top, win.SWP_NOZORDER | win.SWP_NOACTIVATE)
		apply_dpi(app)
		if app.visible { dib_create(app); render(app, false) }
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

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

@(private)
mouse_at :: proc(app: ^App, x, y: f32) {
	app.ui.mx, app.ui.my = x / app.ui.s, y / app.ui.s
}

// Runs the panel and presents. meter_tick: fresh meter read, redraw only the meter card.
// A no-op while hidden (no DIB).
@(private)
render :: proc(app: ^App, meter_tick: bool) {
	if app.canvas.px == nil do return
	m := Panel_Model{
		params = &app.cfg.params,
		status = string(app.status_buf[:app.status_len]),
		status_kind = app.status_kind,
	}
	m.capture, m.capture_sel = device_names(app, true)
	m.playback, m.playback_sel = device_names(app, false)
	if meter_tick {
		now := time.tick_now()
		m.dt = f32(time.duration_seconds(time.tick_diff(app.last_tick, now)))
		app.last_tick = now
		m.stats, m.stats_new = shared.meters_load(app.meters), true
		// Popups and drags only live in the right column and redraw on their own input,
		// so a tick only ever needs the meter card.
		app.canvas.clip = panel_meter_clip(&app.ui)
	} else {
		canvas_full_clip(&app.canvas)
	}

	res := panel_frame(&app.ui, &app.panel, &m)
	c := app.canvas.clip
	rect := win.RECT{c.x0, c.y0, c.x1, c.y1}
	win.InvalidateRect(app.hwnd, &rect, false)

	if res.params do params_changed(app) // the panel edited app.cfg.params in place
	if res.capture >= 0 || res.playback >= 0 {
		if res.capture >= 0 do config.name_set(&app.cfg.devices.capture, res.capture == 0 ? "" : m.capture[res.capture])
		if res.playback >= 0 do config.name_set(&app.cfg.devices.playback, res.playback == 0 ? "" : m.playback[res.playback])
		if !reconcile(app) do retry_arm(app)
		arm_save(app)
		render(app, false) // show the new selection and status
	}
}

// Name list for a combo ([0] = default/auto) and the index of the saved choice.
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

// Physical canvas size for the current DPI.
@(private)
apply_dpi :: proc(app: ^App) {
	s := f32(app.dpi) / 96
	app.ui.s = s
	font_init_gdi(&app.fonts.body,         1, 14 * s, win.FW_NORMAL, FACES[:])
	font_init_gdi(&app.fonts.strong,       2, 14 * s, win.FW_SEMIBOLD, FACES[:])
	font_init_gdi(&app.fonts.caption,      3, 12 * s, win.FW_NORMAL, FACES[:])
	font_init_gdi(&app.fonts.small,        4, 10 * s, win.FW_NORMAL, FACES[:])
	font_init_gdi(&app.fonts.small_strong, 5, 10 * s, win.FW_SEMIBOLD, FACES[:])
	glyph_cache_reset(&app.gc)

	w, h := i32(PANEL_W * s + 0.5), i32(PANEL_H * s + 0.5)
	r := win.RECT{0, 0, w, h}
	AdjustWindowRectExForDpi(&r, STYLE, false, 0, app.dpi)
	win.SetWindowPos(app.hwnd, nil, 0, 0, r.right - r.left, r.bottom - r.top, win.SWP_NOZORDER | win.SWP_NOMOVE | win.SWP_NOACTIVATE)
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

// Hidden windows keep no pixels around.
@(private)
dib_destroy :: proc(app: ^App) {
	if app.mem_dc != nil do win.DeleteDC(app.mem_dc)
	if app.dib != nil do win.DeleteObject(win.HGDIOBJ(app.dib))
	app.mem_dc, app.dib = nil, nil
	app.canvas = {}
}

// Light/dark from AppsUseLightTheme, accent from the system palette; title bar follows.
@(private)
theme_load :: proc(app: ^App) {
	light: u32 = 1
	size := u32(size_of(u32))
	win.RegGetValueW(win.HKEY_CURRENT_USER, `Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`,
		"AppsUseLightTheme", win.RRF_RT_REG_DWORD, nil, &light, &size)
	dark := light == 0

	// AccentPalette: 8 RGBA entries, light3 .. dark3. WinUI uses Light2 on dark, Dark1 on light.
	accent := dark ? DEFAULT_ACCENT_DARK : DEFAULT_ACCENT_LIGHT
	pal: [32]u8
	size = len(pal)
	if win.RegGetValueW(win.HKEY_CURRENT_USER, `Software\Microsoft\Windows\CurrentVersion\Explorer\Accent`,
		"AccentPalette", RRF_RT_REG_BINARY, nil, &pal[0], &size) == 0 && size == 32 {
		e := dark ? 1 : 4
		accent = rgb(pal[e * 4], pal[e * 4 + 1], pal[e * 4 + 2])
	}
	app.ui.th = theme_make(dark, accent)

	b := win.BOOL(dark)
	win.DwmSetWindowAttribute(app.hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &b, size_of(b))
	bg := u32(app.ui.th.bg)
	caption := (bg >> 16) & 0xFF | bg & 0xFF00 | (bg & 0xFF) << 16 // COLORREF is 0x00BBGGRR
	win.DwmSetWindowAttribute(app.hwnd, DWMWA_CAPTION_COLOR, &caption, size_of(caption)) // Win11; ignored before
}

// Visible and not minimized (Win+D minimizes without WM_SYSCOMMAND).
@(private)
window_shown :: proc(app: ^App) -> bool {
	return app.visible && !win.IsIconic(app.hwnd)
}

@(private)
show_window :: proc(app: ^App, show: bool) {
	app.visible = show
	if show {
		if app.dib == nil do dib_create(app)
		// The window opening is when an unnoticed dead device gets picked up.
		if !audio.engine_running(app.engine) && !reconcile(app) do retry_arm(app)
		shared.meters_load(app.meters) // drop the peak held while hidden
		app.last_tick = time.tick_now()
		render(app, false)
		win.ShowWindow(app.hwnd, win.SW_RESTORE)
		win.SetForegroundWindow(app.hwnd)
		win.SetTimer(app.hwnd, TIMER_METER, METER_MS, nil)
	} else {
		win.KillTimer(app.hwnd, TIMER_METER) // zero wakeups in the tray
		win.ShowWindow(app.hwnd, win.SW_HIDE)
		app.panel.popup = .None
		dib_destroy(app)
	}
}

// ---------------------------------------------------------------------------
// Devices
// ---------------------------------------------------------------------------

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
// that's usually speakers, and mic → speakers howls.
@(private)
playback_target :: proc(app: ^App) -> ^audio.Device_Info {
	d := &app.devices
	devs := d.playback[:d.playback_count]
	if name := config.name_string(&app.cfg.devices.playback); len(name) > 0 do return audio.device_find(devs, name)
	for &dev in devs do if audio.is_cable_input(audio.device_name(&dev)) do return &dev
	return nil
}

// Make the open devices match the wanted ones. Restarts only on a mismatch or a dead device,
// so it's cheap to call from every trigger (startup, device change, loss, window shown).
// Doesn't redraw; callers that can run while the window is up do.
@(private)
reconcile :: proc(app: ^App) -> bool {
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
		status(app, "Running  ·  48 kHz  ·  10 ms", .Ok)
	} else {
		app.open_capture.len, app.open_playback.len = 0, 0
		status(app, "Couldn't open the audio devices.", .Error)
	}
	return ok
}

// ---------------------------------------------------------------------------
// Params, status, saving
// ---------------------------------------------------------------------------

// Applies app.cfg.params: the audio thread, the tray tooltip and the config file.
@(private)
params_changed :: proc(app: ^App) {
	shared.exchange_publish(app.exchange, app.cfg.params)
	tray_tip(app)
	arm_save(app)
}

// Bounded retry: RETRY_MAX ticks, then idle until a device change or the window opens.
@(private)
retry_arm :: proc(app: ^App) {
	app.retries_left = RETRY_MAX
	win.SetTimer(app.hwnd, TIMER_RETRY, RETRY_MS, nil)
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
	if app.save_pending && app.cfg_path[0] != 0 do config.config_save(&app.cfg_path, &app.cfg)
	app.save_pending = false
}

// ---------------------------------------------------------------------------
// Tray
// ---------------------------------------------------------------------------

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

// The tooltip only shows bypass, so Explorer is only called when that flips.
@(private)
tray_tip :: proc(app: ^App) {
	if app.cfg.params.bypass == app.tip_bypass do return
	tray_tip_text(app)
	win.Shell_NotifyIconW(win.NIM_MODIFY, &app.tray)
}

@(private)
tray_tip_text :: proc(app: ^App) {
	app.tip_bypass = app.cfg.params.bypass
	tip := app.tip_bypass ? "voz (bypassed)" : "voz"
	n := utf16.encode_string(app.tray.szTip[:len(app.tray.szTip) - 1], tip)
	app.tray.szTip[n] = 0
}

@(private)
tray_menu :: proc(app: ^App, x, y: i32) {
	m := win.CreatePopupMenu()
	defer win.DestroyMenu(m)
	shown := window_shown(app)
	win.AppendMenuW(m, win.MF_STRING, MENU_SHOW, shown ? "Hide" : "Show")
	win.AppendMenuW(m, win.MF_STRING | (app.cfg.params.bypass ? win.MF_CHECKED : 0), MENU_BYPASS, "Bypass")
	win.AppendMenuW(m, win.MF_SEPARATOR, 0, nil)
	win.AppendMenuW(m, win.MF_STRING, MENU_QUIT, "Quit")

	win.SetForegroundWindow(app.hwnd) // otherwise the menu won't close on outside click
	cmd := win.TrackPopupMenu(m, win.TPM_RIGHTBUTTON | win.TPM_RETURNCMD | win.TPM_NONOTIFY | win.TPM_BOTTOMALIGN, x, y, 0, app.hwnd, nil)
	win.PostMessageW(app.hwnd, win.WM_NULL, 0, 0)

	switch cmd {
	case MENU_SHOW:   show_window(app, !shown)
	case MENU_BYPASS: set_bypass(app, !app.cfg.params.bypass)
	case MENU_QUIT:   win.DestroyWindow(app.hwnd)
	}
}

@(private)
set_bypass :: proc(app: ^App, on: bool) {
	app.cfg.params.bypass = on
	params_changed(app)
	render(app, false)
}

// ---------------------------------------------------------------------------
// Hotkeys: plumbing only. Bindings come from config; none are set by default.
// ---------------------------------------------------------------------------

@(private)
hotkeys_register :: proc(app: ^App) {
	for hk, action in app.cfg.hotkeys {
		if hk.vk == 0 do continue
		win.RegisterHotKey(app.hwnd, i32(action) + 1, u32(hk.mods) | MOD_NOREPEAT, u32(hk.vk))
	}
}

@(private)
hotkey_action :: proc(app: ^App, action: config.Hotkey_Action) {
	switch action {
	case .Toggle_Bypass: set_bypass(app, !app.cfg.params.bypass)
	}
}

// ---------------------------------------------------------------------------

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
