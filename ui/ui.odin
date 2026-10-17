package ui

import "base:runtime"
import "core:math"
import "core:strconv"
import "core:unicode/utf16"
import win "core:sys/windows"

import "../audio"
import "../config"
import "../dsp"
import "../shared"

// Native Win32, tray first. The UI thread blocks in GetMessageW. Timers: the meter timer
// (only while visible), the one-shot save debounce, a one-shot device-change debounce, and a
// bounded retry while a device is missing. Idle in the tray with working devices: no wakeups.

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

@(private) CTRL_ID_BASE :: 100
@(private) TRAY_ID      :: 1
@(private) ICON_ID      :: 1 // resources.rc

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

foreign import user32 "system:User32.lib"
@(private, default_calling_convention = "system")
foreign user32 {
	SystemParametersInfoForDpi :: proc(uiAction, uiParam: win.UINT, pvParam: rawptr, fWinIni, dpi: win.UINT) -> win.BOOL ---
	AdjustWindowRectExForDpi   :: proc(lpRect: ^win.RECT, dwStyle: win.DWORD, bMenu: win.BOOL, dwExStyle: win.DWORD, dpi: win.UINT) -> win.BOOL ---
	IsDialogMessageW           :: proc(hDlg: win.HWND, lpMsg: ^win.MSG) -> win.BOOL ---
}

// Display order: layout walks this enum top to bottom (see Spec.column / Spec.below).
Control_ID :: enum u16 {
	Capture_Device, Playback_Device,
	Bypass, Input_Gain,
	Highpass_On, Highpass_Hz,
	Gate_On, Gate_Thresh, Gate_Release,
	EQ_Band0_Gain, EQ_Band1_Gain, EQ_Band2_Gain, EQ_Band3_Gain,
	Comp_On, Comp_Thresh, Comp_Ratio, Comp_Makeup,
	Output_Gain,
	Meter_In, Meter_Out, Meter_GR,
	Status,
}

@(private) Kind :: enum u8 { Combo, Check, Slider, Meter, Status }

// Sliders and checks point at a field of dsp.Params by byte offset.
@(private) Spec :: struct {
	kind:   Kind,
	label:  string,
	offset: uintptr,
	lo, hi: f32,
	step:   f32,
	unit:   string,
	gap:    bool, // extra space above (section start)
	column: bool, // starts the right-hand column
	below:  bool, // starts the full-width area under both columns
}

@(private) EQ_GAIN :: offset_of(dsp.Params, eq) + offset_of(dsp.EQ_Band, gain_db)
@(private) EQS     :: size_of(dsp.EQ_Band)

@(private, rodata)
SPECS := [Control_ID]Spec{
	.Capture_Device  = {kind = .Combo,  label = "Microphone"},
	.Playback_Device = {kind = .Combo,  label = "Output"},
	.Bypass          = {kind = .Check,  label = "Bypass", offset = offset_of(dsp.Params, bypass), gap = true},
	.Input_Gain      = {kind = .Slider, label = "Input gain",   offset = offset_of(dsp.Params, input_gain_db),   lo = -24, hi = 24,  step = 0.5, unit = " dB"},
	.Highpass_On     = {kind = .Check,  label = "High-pass",    offset = offset_of(dsp.Params, highpass_on), gap = true},
	.Highpass_Hz     = {kind = .Slider, label = "Cutoff",       offset = offset_of(dsp.Params, highpass_hz),     lo = 20,  hi = 300, step = 5,   unit = " Hz"},
	.Gate_On         = {kind = .Check,  label = "Noise gate",   offset = offset_of(dsp.Params, gate_on), gap = true},
	.Gate_Thresh     = {kind = .Slider, label = "Threshold",    offset = offset_of(dsp.Params, gate_thresh_db),  lo = -80, hi = 0,   step = 1,   unit = " dB"},
	.Gate_Release    = {kind = .Slider, label = "Release",      offset = offset_of(dsp.Params, gate_release_ms), lo = 10,  hi = 1000, step = 10, unit = " ms"},
	.EQ_Band0_Gain   = {kind = .Slider, label = "EQ band 1",    offset = EQ_GAIN + 0 * EQS, lo = -12, hi = 12, step = 0.5, unit = " dB", column = true},
	.EQ_Band1_Gain   = {kind = .Slider, label = "EQ band 2",    offset = EQ_GAIN + 1 * EQS, lo = -12, hi = 12, step = 0.5, unit = " dB"},
	.EQ_Band2_Gain   = {kind = .Slider, label = "EQ band 3",    offset = EQ_GAIN + 2 * EQS, lo = -12, hi = 12, step = 0.5, unit = " dB"},
	.EQ_Band3_Gain   = {kind = .Slider, label = "EQ band 4",    offset = EQ_GAIN + 3 * EQS, lo = -12, hi = 12, step = 0.5, unit = " dB"},
	.Comp_On         = {kind = .Check,  label = "Compressor",   offset = offset_of(dsp.Params, comp_on), gap = true},
	.Comp_Thresh     = {kind = .Slider, label = "Threshold",    offset = offset_of(dsp.Params, comp_thresh_db),  lo = -60, hi = 0,  step = 1,   unit = " dB"},
	.Comp_Ratio      = {kind = .Slider, label = "Ratio",        offset = offset_of(dsp.Params, comp_ratio),      lo = 1,   hi = 10, step = 0.1, unit = ":1"},
	.Comp_Makeup     = {kind = .Slider, label = "Makeup",       offset = offset_of(dsp.Params, comp_makeup_db),  lo = 0,   hi = 24, step = 0.5, unit = " dB"},
	.Output_Gain     = {kind = .Slider, label = "Output gain",  offset = offset_of(dsp.Params, output_gain_db),  lo = -24, hi = 24, step = 0.5, unit = " dB", gap = true},
	.Meter_In        = {kind = .Meter,  label = "In", gap = true, below = true},
	.Meter_Out       = {kind = .Meter,  label = "Out"},
	.Meter_GR        = {kind = .Meter,  label = "Reduction"},
	.Status          = {kind = .Status},
}

@(private) METER_RANGE :: 600 // progress bar units: 0.1 dB over -60..0 dB (or 0..60 dB GR)

App :: struct {
	hinst:     win.HINSTANCE,
	hwnd:      win.HWND,                // settings window (hidden by default)
	controls:  [Control_ID]win.HWND,
	labels:    [Control_ID]win.HWND,    // left-hand names
	values:    [Control_ID]win.HWND,    // right-hand value readouts (sliders)
	tray:      win.NOTIFYICONDATAW,
	font:      win.HFONT,
	dpi:       u32,
	visible:   bool,
	taskbar_created: u32,               // re-add the tray icon when Explorer restarts

	cfg:       config.Config,           // UI-owned copy of params
	cfg_path:  config.Path,             // empty if %APPDATA% couldn't be resolved: never saves
	devices:   audio.Device_List,
	devices_hash: u64,                  // refill combos only when the device list changed
	open_capture:  config.Name,         // what the engine has open right now
	open_playback: config.Name,
	engine:    ^audio.Engine,
	exchange:  ^shared.Param_Exchange,
	meters:    ^shared.Meters,
	save_pending: bool,
	retries_left: int,                  // bounded device retry; 0 = timer off
	ctx:       runtime.Context,         // context for wnd_proc (main may install a panic allocator)
}

@(private) g_app: ^App // the one window; wnd_proc has no other way in

// Registers the class, creates window + controls + tray icon, opens the audio devices.
ui_init :: proc(app: ^App, show: bool) -> bool {
	g_app = app
	app.ctx = context
	app.hinst = win.HINSTANCE(win.GetModuleHandleW(nil))

	icc := win.INITCOMMONCONTROLSEX{size_of(win.INITCOMMONCONTROLSEX), win.ICC_BAR_CLASSES | win.ICC_PROGRESS_CLASS | win.ICC_STANDARD_CLASSES}
	win.InitCommonControlsEx(&icc)

	class_name: win.wstring = "voz"
	wc := win.WNDCLASSEXW{
		cbSize        = size_of(win.WNDCLASSEXW),
		lpfnWndProc   = wnd_proc,
		hInstance     = app.hinst,
		hIcon         = load_icon(app, win.SM_CXICON),
		hIconSm       = load_icon(app, win.SM_CXSMICON),
		hCursor       = win.LoadCursorW(nil, cast(win.wstring)win.MAKEINTRESOURCEW(IDC_ARROW)),
		hbrBackground = win.HBRUSH(uintptr(win.COLOR_BTNFACE + 1)),
		lpszClassName = class_name,
	}
	if win.RegisterClassExW(&wc) == 0 do return false

	app.hwnd = win.CreateWindowExW(win.WS_EX_CONTROLPARENT, class_name, "voz", STYLE,
		win.CW_USEDEFAULT, win.CW_USEDEFAULT, 640, 400, nil, nil, app.hinst, nil)
	if app.hwnd == nil do return false
	app.dpi = win.GetDpiForWindow(app.hwnd)

	create_controls(app)
	apply_dpi(app)
	controls_from_params(app)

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
		if app.visible && IsDialogMessageW(app.hwnd, &msg) do continue // Tab between controls
		win.TranslateMessage(&msg)
		win.DispatchMessageW(&msg)
	}
}

// Stops audio and flushes a pending save. The tray icon goes in WM_DESTROY.
ui_shutdown :: proc(app: ^App) {
	audio.engine_stop(app.engine)
	save_now(app)
	if app.font != nil do win.DeleteObject(win.HGDIOBJ(app.font))
}

// ---------------------------------------------------------------------------
// Window procedure
// ---------------------------------------------------------------------------

@(private) STYLE :: win.WS_OVERLAPPED | win.WS_CAPTION | win.WS_SYSMENU | win.WS_MINIMIZEBOX

@(private)
wnd_proc :: proc "system" (hwnd: win.HWND, msg: u32, wp: win.WPARAM, lp: win.LPARAM) -> win.LRESULT {
	app := g_app
	if app == nil || app.hwnd == nil do return win.DefWindowProcW(hwnd, msg, wp, lp)
	context = app.ctx

	switch msg {
	case win.WM_HSCROLL:
		if lp != 0 {
			id := win.GetDlgCtrlID(win.HWND(uintptr(lp))) - CTRL_ID_BASE
			if id >= 0 && id < len(Control_ID) do params_from_control(app, Control_ID(id))
		}
		return 0

	case win.WM_COMMAND:
		code := win.HIWORD(wp)
		id := int(win.LOWORD(wp)) - CTRL_ID_BASE
		if id < 0 || id >= len(Control_ID) do return 0
		cid := Control_ID(id)
		switch SPECS[cid].kind {
		case .Check: if code == win.BN_CLICKED do params_from_control(app, cid)
		case .Combo: if code == win.CBN_SELENDOK do device_from_combo(app, cid) // not SELCHANGE: arrow keys would restart audio per step
		case .Slider, .Meter, .Status:
		}
		return 0

	case win.WM_TIMER:
		switch wp {
		case TIMER_METER:
			meters_update(app)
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
		case TIMER_RETRY:
			app.retries_left -= 1
			if reconcile(app) do app.retries_left = 0
			if app.retries_left <= 0 do win.KillTimer(hwnd, TIMER_RETRY)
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

	case win.WM_ENDSESSION:
		if wp != 0 do save_now(app) // logoff/shutdown inside the save debounce
		return 0

	case win.WM_SYSCOMMAND:
		if wp & 0xFFF0 == win.SC_MINIMIZE { show_window(app, false); return 0 } // minimize = hide to tray

	case win.WM_CLOSE:
		show_window(app, false) // close hides; quit lives in the tray menu
		return 0

	case win.WM_DPICHANGED:
		app.dpi = u32(win.HIWORD(wp))
		r := (^win.RECT)(uintptr(lp))
		win.SetWindowPos(hwnd, nil, r.left, r.top, r.right - r.left, r.bottom - r.top, win.SWP_NOZORDER | win.SWP_NOACTIVATE)
		apply_dpi(app)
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
// Controls
// ---------------------------------------------------------------------------

@(private)
create_controls :: proc(app: ^App) {
	child :: win.WS_CHILD | win.WS_VISIBLE
	for id in Control_ID {
		s := &SPECS[id]
		hmenu := win.HMENU(uintptr(int(id) + CTRL_ID_BASE))
		label_buf: [64]u16
		label := s.label
		eq_name: [32]u8
		if id >= .EQ_Band0_Gain && id <= .EQ_Band3_Gain {
			label = eq_label(eq_name[:], &app.cfg.params.eq[int(id) - int(Control_ID.EQ_Band0_Gain)])
		}
		wlabel := wstr(label_buf[:], label)

		switch s.kind {
		case .Combo:
			app.labels[id]   = win.CreateWindowExW(0, "Static", wlabel, child, 0, 0, 0, 0, app.hwnd, nil, app.hinst, nil)
			app.controls[id] = win.CreateWindowExW(0, "ComboBox", nil, child | win.WS_TABSTOP | win.WS_VSCROLL | win.CBS_DROPDOWNLIST,
				0, 0, 0, 0, app.hwnd, hmenu, app.hinst, nil)
		case .Check:
			app.controls[id] = win.CreateWindowExW(0, "Button", wlabel, child | win.WS_TABSTOP | win.BS_AUTOCHECKBOX,
				0, 0, 0, 0, app.hwnd, hmenu, app.hinst, nil)
		case .Slider:
			app.labels[id]   = win.CreateWindowExW(0, "Static", wlabel, child, 0, 0, 0, 0, app.hwnd, nil, app.hinst, nil)
			app.controls[id] = win.CreateWindowExW(0, "msctls_trackbar32", nil, child | win.WS_TABSTOP | win.TBS_HORZ | win.TBS_NOTICKS,
				0, 0, 0, 0, app.hwnd, hmenu, app.hinst, nil)
			app.values[id]   = win.CreateWindowExW(0, "Static", nil, child | win.SS_RIGHT, 0, 0, 0, 0, app.hwnd, nil, app.hinst, nil)
			steps := int(math.round((s.hi - s.lo) / s.step))
			win.SendMessageW(app.controls[id], win.TBM_SETRANGEMIN, 0, 0)
			win.SendMessageW(app.controls[id], win.TBM_SETRANGEMAX, 0, win.LPARAM(steps))
			win.SendMessageW(app.controls[id], win.TBM_SETPAGESIZE, 0, win.LPARAM(max(steps / 10, 1)))
		case .Meter:
			app.labels[id]   = win.CreateWindowExW(0, "Static", wlabel, child, 0, 0, 0, 0, app.hwnd, nil, app.hinst, nil)
			app.controls[id] = win.CreateWindowExW(0, "msctls_progress32", nil, child | win.PBS_SMOOTH,
				0, 0, 0, 0, app.hwnd, hmenu, app.hinst, nil)
			win.SendMessageW(app.controls[id], win.PBM_SETRANGE32, 0, METER_RANGE)
		case .Status:
			app.controls[id] = win.CreateWindowExW(0, "Static", nil, child, 0, 0, 0, 0, app.hwnd, hmenu, app.hinst, nil)
		}
	}
}

// Two columns of rows, then meters + status full width. 96-DPI units, scaled.
@(private)
apply_dpi :: proc(app: ^App) {
	px :: proc(app: ^App, v: i32) -> i32 { return (v * i32(app.dpi) + 48) / 96 }

	MARGIN :: 12; LABEL_W :: 92; CTRL_W :: 160; VALUE_W :: 52; GAP :: 4
	ROW_H :: 24; CTRL_H :: 22; SECTION :: 8; COL_GAP :: 20
	COL_W    :: LABEL_W + GAP + CTRL_W + GAP + VALUE_W
	CLIENT_W :: MARGIN + COL_W + COL_GAP + COL_W + MARGIN

	// Font: the system message font at this DPI.
	if app.font != nil do win.DeleteObject(win.HGDIOBJ(app.font))
	ncm := win.NONCLIENTMETRICSW{cbSize = size_of(win.NONCLIENTMETRICSW)}
	if SystemParametersInfoForDpi(win.SPI_GETNONCLIENTMETRICS, size_of(win.NONCLIENTMETRICSW), &ncm, 0, app.dpi) {
		app.font = win.CreateFontIndirectW(&ncm.lfMessageFont)
	} else {
		app.font = win.HFONT(win.GetStockObject(win.DEFAULT_GUI_FONT))
	}

	place :: proc(app: ^App, h: win.HWND, x, y, w, ht: i32) {
		if h == nil do return
		win.SendMessageW(h, win.WM_SETFONT, win.WPARAM(uintptr(app.font)), 0) // before sizing: combos size their list from the font
		win.SetWindowPos(h, nil, x, y, w, ht, win.SWP_NOZORDER | win.SWP_NOACTIVATE)
	}

	top := px(app, MARGIN)
	x0 := px(app, MARGIN)
	y := top
	y_left := top
	full_w := px(app, CLIENT_W - 2 * MARGIN)
	for id in Control_ID {
		s := &SPECS[id]
		if s.column { y_left = y; y = top; x0 = px(app, MARGIN + COL_W + COL_GAP) }
		if s.below  { y = max(y, y_left); x0 = px(app, MARGIN) }
		if s.gap do y += px(app, SECTION)

		x_ctrl  := x0 + px(app, LABEL_W + GAP)
		x_value := x0 + px(app, LABEL_W + GAP + CTRL_W + GAP)
		ly := y + px(app, 4) // static text baseline next to a 22px control
		switch s.kind {
		case .Combo:
			place(app, app.labels[id], x0, ly, px(app, LABEL_W), px(app, 18))
			place(app, app.controls[id], x_ctrl, y, px(app, CTRL_W + GAP + VALUE_W), px(app, 240)) // height = drop list
		case .Check:
			place(app, app.controls[id], x0, y, px(app, LABEL_W + GAP + CTRL_W), px(app, CTRL_H))
		case .Slider:
			place(app, app.labels[id], x0 + px(app, 16), ly, px(app, LABEL_W - 16), px(app, 18)) // indented under its section
			place(app, app.controls[id], x_ctrl, y, px(app, CTRL_W), px(app, CTRL_H))
			place(app, app.values[id], x_value, ly, px(app, VALUE_W), px(app, 18))
		case .Meter:
			place(app, app.labels[id], x0, ly, px(app, LABEL_W), px(app, 18))
			place(app, app.controls[id], x_ctrl, y + px(app, 5), full_w - px(app, LABEL_W + GAP), px(app, 12))
		case .Status:
			place(app, app.controls[id], x0, ly, full_w, px(app, 18))
		}
		y += px(app, ROW_H)
	}

	r := win.RECT{0, 0, px(app, CLIENT_W), y + px(app, MARGIN)}
	AdjustWindowRectExForDpi(&r, STYLE, false, win.WS_EX_CONTROLPARENT, app.dpi)
	win.SetWindowPos(app.hwnd, nil, 0, 0, r.right - r.left, r.bottom - r.top, win.SWP_NOZORDER | win.SWP_NOMOVE | win.SWP_NOACTIVATE)
}

// Params → every control.
@(private)
controls_from_params :: proc(app: ^App) {
	base := uintptr(&app.cfg.params)
	for id in Control_ID {
		s := &SPECS[id]
		#partial switch s.kind {
		case .Check:
			on := (^bool)(rawptr(base + s.offset))^
			win.SendMessageW(app.controls[id], win.BM_SETCHECK, on ? win.BST_CHECKED : 0, 0)
		case .Slider:
			v := (^f32)(rawptr(base + s.offset))^
			pos := int(math.round((clamp(v, s.lo, s.hi) - s.lo) / s.step))
			win.SendMessageW(app.controls[id], win.TBM_SETPOS, 1, win.LPARAM(pos))
			value_text(app, id, v)
		}
	}
	for i in 0 ..< dsp.EQ_BANDS {
		id := Control_ID(int(Control_ID.EQ_Band0_Gain) + i)
		win.EnableWindow(app.controls[id], app.cfg.params.eq[i].kind != .Off)
	}
}

// One control changed → Params → publish → arm save.
@(private)
params_from_control :: proc(app: ^App, id: Control_ID) {
	s := &SPECS[id]
	base := uintptr(&app.cfg.params)
	#partial switch s.kind {
	case .Check:
		on := win.SendMessageW(app.controls[id], win.BM_GETCHECK, 0, 0) == win.BST_CHECKED
		(^bool)(rawptr(base + s.offset))^ = on
		if id == .Bypass do tray_tip(app)
	case .Slider:
		pos := f32(win.SendMessageW(app.controls[id], win.TBM_GETPOS, 0, 0))
		v := s.lo + pos * s.step
		(^f32)(rawptr(base + s.offset))^ = v
		value_text(app, id, v)
	case:
		return
	}
	shared.exchange_publish(app.exchange, app.cfg.params)
	arm_save(app)
}

// Fixed-point text without strconv's forced '+' sign.
@(private)
num_text :: proc(buf: []u8, v: f32, decimals: int) -> string {
	s := strconv.write_float(buf, f64(v), 'f', decimals, 32)
	return len(s) > 0 && s[0] == '+' ? s[1:] : s
}

@(private)
value_text :: proc(app: ^App, id: Control_ID, v: f32) {
	s := &SPECS[id]
	num: [32]u8
	txt: [48]u8
	n := copy(txt[:], num_text(num[:], v, s.step < 1 ? 1 : 0))
	n += copy(txt[n:], s.unit)
	w: [48]u16
	win.SetWindowTextW(app.values[id], wstr(w[:], string(txt[:n])))
}

@(private)
eq_label :: proc(buf: []u8, b: ^dsp.EQ_Band) -> string {
	num: [16]u8
	hz := b.freq_hz
	n := 0
	if hz >= 1000 {
		n += copy(buf[n:], num_text(num[:], hz / 1000, hz < 10000 && math.mod(hz, 1000) != 0 ? 1 : 0))
		n += copy(buf[n:], " kHz")
	} else {
		n += copy(buf[n:], num_text(num[:], hz, 0))
		n += copy(buf[n:], " Hz")
	}
	switch b.kind {
	case .Low_Shelf:  n += copy(buf[n:], " low")
	case .High_Shelf: n += copy(buf[n:], " high")
	case .Peaking, .Off:
	}
	return string(buf[:n])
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

@(private)
meters_update :: proc(app: ^App) {
	st := shared.meters_load(app.meters)
	to_db :: proc(p: f32) -> i32 {
		if p <= 0.001 do return 0
		return i32(clamp((20 * math.log10(p) + 60) * 10, 0, METER_RANGE))
	}
	set :: proc(h: win.HWND, v: i32) {
		// Visual-styles progress bars animate toward the target; stepping past and back snaps them.
		if v < METER_RANGE do win.SendMessageW(h, win.PBM_SETPOS, win.WPARAM(v + 1), 0)
		win.SendMessageW(h, win.PBM_SETPOS, win.WPARAM(v), 0)
	}
	set(app.controls[.Meter_In],  to_db(st.in_peak))
	set(app.controls[.Meter_Out], to_db(st.out_peak))
	set(app.controls[.Meter_GR],  i32(clamp(st.comp_gr_db * 10, 0, METER_RANGE)))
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
		win.ShowWindow(app.hwnd, win.SW_RESTORE)
		win.SetForegroundWindow(app.hwnd)
		shared.meters_load(app.meters) // drop the peak held while hidden
		win.SetTimer(app.hwnd, TIMER_METER, METER_MS, nil)
		if !audio.engine_running(app.engine) && !reconcile(app) do retry_arm(app)
	} else {
		win.KillTimer(app.hwnd, TIMER_METER) // zero wakeups in the tray
		win.ShowWindow(app.hwnd, win.SW_HIDE)
	}
}

// ---------------------------------------------------------------------------
// Devices
// ---------------------------------------------------------------------------

// Re-enumerate. Refill the combos (index 0 = default mic / auto VB-Cable) only if the list
// changed, so a retry tick never closes an open dropdown.
@(private)
devices_refresh :: proc(app: ^App) {
	audio.engine_enumerate(app.engine, &app.devices)
	d := &app.devices

	h := u64(14695981039346656037) // FNV-1a over names + default flags
	mix :: proc(h: ^u64, b: u8) { h^ = (h^ ~ u64(b)) * 1099511628211 }
	for &dev in d.capture[:d.capture_count] {
		for b in transmute([]u8)audio.device_name(&dev) do mix(&h, b)
		mix(&h, dev.is_default ? 1 : 0)
	}
	mix(&h, 0xFF)
	for &dev in d.playback[:d.playback_count] {
		for b in transmute([]u8)audio.device_name(&dev) do mix(&h, b)
		mix(&h, dev.is_default ? 1 : 0)
	}
	if h == app.devices_hash do return
	app.devices_hash = h

	fill :: proc(combo: win.HWND, devs: []audio.Device_Info, first: win.wstring, chosen: string) {
		win.SendMessageW(combo, win.CB_RESETCONTENT, 0, 0)
		win.SendMessageW(combo, win.CB_ADDSTRING, 0, win.LPARAM(transmute(uintptr)first))
		sel := 0
		for &dev, i in devs {
			w: [260]u16
			name := audio.device_name(&dev)
			win.SendMessageW(combo, win.CB_ADDSTRING, 0, win.LPARAM(transmute(uintptr)wstr(w[:], name)))
			if name == chosen do sel = i + 1
		}
		win.SendMessageW(combo, win.CB_SETCURSEL, win.WPARAM(sel), 0)
	}
	fill(app.controls[.Capture_Device], d.capture[:d.capture_count], "Default", config.name_string(&app.cfg.devices.capture))
	fill(app.controls[.Playback_Device], d.playback[:d.playback_count], "VB-Cable (auto)", config.name_string(&app.cfg.devices.playback))
}

// Saved mic if connected, else the current Windows default (a mic fallback is harmless).
@(private)
capture_target :: proc(app: ^App) -> ^audio.Device_Info {
	d := &app.devices
	devs := d.capture[:d.capture_count]
	if dev := audio.device_find(devs, config.name_string(&app.cfg.devices.capture)); dev != nil do return dev
	return audio.device_default(devs)
}

// Saved output, or the first VB-Cable input when none is saved. Never the default output:
// that's usually speakers, and mic → speakers howls.
@(private)
playback_target :: proc(app: ^App) -> ^audio.Device_Info {
	d := &app.devices
	devs := d.playback[:d.playback_count]
	if name := config.name_string(&app.cfg.devices.playback); len(name) > 0 do return audio.device_find(devs, name)
	for &dev in devs {
		name := audio.device_name(&dev)
		if len(name) >= 11 && name[:11] == "CABLE Input" do return &dev
	}
	return nil
}

// Make the open devices match the wanted ones. Restarts only on a mismatch or a dead device,
// so it's cheap to call from every trigger (startup, device change, loss, window shown).
@(private)
reconcile :: proc(app: ^App) -> bool {
	devices_refresh(app)
	play := playback_target(app)
	if play == nil {
		audio.engine_stop(app.engine)
		app.open_capture.len, app.open_playback.len = 0, 0
		saved := config.name_string(&app.cfg.devices.playback)
		status(app, saved == "" ? "VB-Cable not found. Install it, or pick an output." : "Output device not connected.")
		return false
	}
	cap := capture_target(app)
	cap_name := cap != nil ? audio.device_name(cap) : ""
	if audio.engine_running(app.engine) &&
	   config.name_string(&app.open_playback) == audio.device_name(play) &&
	   config.name_string(&app.open_capture) == cap_name {
		return true
	}

	ok := audio.engine_start(app.engine, cap != nil ? &cap.id : nil, &play.id, audio.DEFAULT_PERIOD_FRAMES)
	if ok {
		config.name_set(&app.open_capture, cap_name)
		config.name_set(&app.open_playback, audio.device_name(play))
	} else {
		app.open_capture.len, app.open_playback.len = 0, 0
	}
	status(app, ok ? "Running" : "Couldn't open the audio devices.")
	return ok
}

@(private)
device_from_combo :: proc(app: ^App, id: Control_ID) {
	sel := int(win.SendMessageW(app.controls[id], win.CB_GETCURSEL, 0, 0))
	d := &app.devices
	name := ""
	if id == .Capture_Device {
		if sel > 0 && sel <= d.capture_count do name = audio.device_name(&d.capture[sel - 1])
		config.name_set(&app.cfg.devices.capture, name)
	} else {
		if sel > 0 && sel <= d.playback_count do name = audio.device_name(&d.playback[sel - 1])
		config.name_set(&app.cfg.devices.playback, name)
	}
	if !reconcile(app) do retry_arm(app)
	arm_save(app)
}

// Bounded retry: RETRY_MAX ticks, then idle until a device change or the window opens.
@(private)
retry_arm :: proc(app: ^App) {
	app.retries_left = RETRY_MAX
	win.SetTimer(app.hwnd, TIMER_RETRY, RETRY_MS, nil)
}

@(private)
status :: proc(app: ^App, s: string) {
	w: [128]u16
	win.SetWindowTextW(app.controls[.Status], wstr(w[:], s))
}

// ---------------------------------------------------------------------------
// Tray
// ---------------------------------------------------------------------------

@(private)
load_icon :: proc(app: ^App, metric: i32) -> win.HICON {
	sz := win.GetSystemMetricsForDpi(metric, app.dpi if app.dpi != 0 else 96)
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
	tray_tip(app)
	win.Shell_NotifyIconW(win.NIM_ADD, t)
	win.Shell_NotifyIconW(win.NIM_SETVERSION, t)
}

@(private)
tray_tip :: proc(app: ^App) {
	tip := app.cfg.params.bypass ? "voz (bypassed)" : "voz"
	n := utf16.encode_string(app.tray.szTip[:len(app.tray.szTip) - 1], tip)
	app.tray.szTip[n] = 0
	if app.tray.cbSize != 0 do win.Shell_NotifyIconW(win.NIM_MODIFY, &app.tray)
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
	win.SendMessageW(app.controls[.Bypass], win.BM_SETCHECK, on ? win.BST_CHECKED : 0, 0)
	tray_tip(app)
	shared.exchange_publish(app.exchange, app.cfg.params)
	arm_save(app)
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

// UTF-8 → NUL-terminated UTF-16 in buf (truncates).
@(private)
wstr :: proc(buf: []u16, s: string) -> win.wstring {
	n := utf16.encode_string(buf[:len(buf) - 1], s)
	buf[n] = 0
	return win.wstring(&buf[0])
}
