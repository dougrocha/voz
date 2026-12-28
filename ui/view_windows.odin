package voz_ui

import "base:runtime"
import "core:math"
import "core:sync"
import win "core:sys/windows"

import "../audio"
import "../config"
import "../shared"
import vd "veil:draw"
import vk "veil:graphics/backend"
import "veil:input"
import "veil:platform"
import txt "veil:text"
import v "veil:ui"

// The window process: a veil window, its GPU device, fonts and UI state, showing the state in the
// link and sending back what the user changes. See link_windows.odin.

@(private) TARGET_FORMAT :: vk.Format.Bgra8_Unorm
@(private) RETRY_S       :: 0.015 // nothing was presented, so nothing paced us
@(private) FRAME_HOOK    :: 1
@(private) METER_S       :: 0.033
@(private) LINGER_S      :: 15 // hidden this long, the process ends; until then showing it again is instant

@(private)
View :: struct {
	link:      ^Link,
	state:     State,  // our copy of link.state
	seen:      u32,    // the link.seq it came from
	front:     u32,    // the last state.front acted on
	shown:     bool,
	hidden_at: f64,
	minimized: bool,   // as of the last tick
	sys:       platform.Platform,
	panel:     Panel,
	meter_at:  f64,    // last meter reading
	capture_names, playback_names, monitor_names: [audio.MAX_DEVICES + 1]string,
	default_bufs: [2][192]u8, // "Default (Yeti)" for the capture and monitor lists
	ctx:       runtime.Context,
	window:    ^platform.Window,
	gpu:       vk.Context,
	surface:   vk.Surface,
	swapchain: vk.Swapchain,
	renderer:  vd.Renderer,
	fonts:     txt.System,
	c:         v.Context,
	list:      vd.List,
	theme:     v.Theme,
	look:      input.Look,
	gamma:     txt.Gamma,
	gamma_monitor: rawptr,
	out:       v.Frame_Out,
	dirty:     bool,
	in_tick:   bool,
	retry_at:  f64,
	hash:      u64, // what the last frame drew, to skip one that looks the same
}

@(private) EXIT_NO_WINDOW :: 3

// Shows the window until voz no longer wants it. Returns the process's exit code.
view_run :: proc(handle: win.HANDLE) -> int {
	w := new(View)
	w.ctx = context
	w.link = link_open(handle)
	if w.link == nil do return EXIT_NO_WINDOW
	state_pull(w.link, &w.state, &w.seen)
	panel_init(&w.panel)
	w.panel.page = w.link.page
	if !platform.init(&w.sys) || !view_make(w) do return EXIT_NO_WINDOW
	sync.atomic_store(&w.link.live.window, win.HWND(w.window.hwnd))

	for {
		if platform.pump(&w.sys) do return 0
		view_pull(w)
		if w.state.visible && (!w.shown || w.front != w.state.front) do view_show(w)
		if !w.state.visible && w.shown do view_hide(w)
		until := w.hidden_at + LINGER_S
		if w.shown {
			view_tick(w)
			until = view_due(w)
		} else if platform.now() >= until {
			return 0 // Windows and the driver take back the rest
		}
		seconds := until - platform.now()
		platform.wait(&w.sys, seconds >= 3600 ? win.INFINITE : u32(math.ceil(max(seconds, 0) * 1000)))
	}
}

@(private)
view_pull :: proc(w: ^View) {
	if state_pull(w.link, &w.state, &w.seen) do w.dirty = true
}

@(private)
view_show :: proc(w: ^View) {
	hwnd := win.HWND(w.window.hwnd)
	w.front = w.state.front
	if !w.shown {
		w.shown = true
		// A click that came as it was hiding isn't for now. It did lose focus and the pointer, and
		// the theme may have changed.
		clear(&w.window.events)
		append(&w.window.events, input.Focus_Event{}, input.Mouse_Leave{})
		w.look, w.gamma_monitor = platform.look(&w.sys), nil
		view_wake(w)
		view_frame(w, w.window.events[:]) // the first frame, so it doesn't come up blank
		platform.window_show(w.window, activate = true)
	}
	if win.IsIconic(hwnd) do win.ShowWindow(hwnd, win.SW_RESTORE)
	win.SetForegroundWindow(hwnd)
}

@(private)
view_hide :: proc(w: ^View) {
	view_remember(w)
	w.shown, w.hidden_at = false, platform.now()
	w.panel.capturing = false // no frame will end it
	view_recording(w)
	platform.window_hide(w.window)
}

// Tells voz when recording a shortcut starts or ends: it keeps the global ones off meanwhile.
@(private)
view_recording :: proc(w: ^View) {
	if w.link.live.recording == w.panel.capturing do return
	sync.atomic_store(&w.link.live.recording, w.panel.capturing)
	win.PostMessageW(w.link.host, WM_APP_RECORDING, 0, 0)
}

@(private)
view_remember :: proc(w: ^View) {
	if win.IsIconic(win.HWND(w.window.hwnd)) do return
	b := platform.window_bounds(w.window)
	w.link.corner, w.link.placed = {b.x, b.y}, true
}

// The meter starts fresh, and everything is drawn again.
@(private)
view_wake :: proc(w: ^View) {
	shared.meters_reset(&w.link.meters)
	w.meter_at, w.hash, w.dirty = platform.now(), 0, true
}

@(private)
view_make :: proc(w: ^View) -> bool {
	sys := &w.sys
	w.look = platform.look(sys)

	desc := platform.Window_Desc{
		title   = "voz",
		size    = {PANEL_W, PANEL_H},
		on_tick = proc(user: rawptr) { view_tick((^View)(user)) }, // while Windows runs its own loop, e.g. a drag
		user    = w,
	}
	if w.link.placed {
		at := win.POINT{w.link.corner.x + PANEL_W / 2, w.link.corner.y + HEADER / 2}
		if win.MonitorFromPoint(at, .MONITOR_DEFAULTTONULL) != nil do desc.position = w.link.corner // its monitor may be gone
	}
	w.window = platform.window_create(sys, desc)
	if w.window == nil do return false
	hwnd := win.HWND(w.window.hwnd)
	win.SendMessageW(hwnd, win.WM_SETICON, 1, win.LPARAM(uintptr(load_icon(win.SM_CXICON))))
	win.SendMessageW(hwnd, win.WM_SETICON, 0, win.LPARAM(uintptr(load_icon(win.SM_CXSMICON))))
	win.SetWindowSubclass(hwnd, view_frame_proc, FRAME_HOOK, uint(uintptr(w)))
	view_fix_size(w)

	loader := vk.vulkan_loader_win32() or_return
	vk.instance_init(&w.gpu, {app_name = "voz", loader = loader, extensions = vk.WIN32_INSTANCE_EXTENSIONS[:]}) or_return
	w.surface = vk.surface_create_win32(&w.gpu, w.window.hinstance, w.window.hwnd) or_return
	vk.device_init(&w.gpu, {profile = .UI, prefer = .Low_Power, present_to = w.surface}) or_return
	_, _ = txt.dwrite_system_init(&w.fonts, w.look.cleartype ? .Lcd : .Grayscale) or_return
	vd.renderer_init(&w.renderer, {
		ctx = &w.gpu, text = &w.fonts, target_format = TARGET_FORMAT, max_textures = 32, staging_bytes = 2 << 20,
		grayscale = !w.look.cleartype,
	}) or_return
	v.init(&w.c, &w.fonts)
	w.swapchain = vk.swapchain_create(&w.gpu, w.surface, {
		width = u32(w.window.client.x), height = u32(w.window.client.y), format = TARGET_FORMAT, present_mode = .Fifo, direct = true,
	}) or_return
	return true
}

// veil's main windows resize; the panel is one size. Dropping the sizing border changes the frame,
// so measure what the client area came out as and correct the outside.
@(private)
view_fix_size :: proc(w: ^View) {
	hwnd := win.HWND(w.window.hwnd)
	style := win.GetWindowLongPtrW(hwnd, win.GWL_STYLE)
	win.SetWindowLongPtrW(hwnd, win.GWL_STYLE, style & ~win.LONG_PTR(win.WS_THICKFRAME | win.WS_MAXIMIZEBOX))
	FLAGS :: win.SWP_NOMOVE | win.SWP_NOZORDER | win.SWP_NOACTIVATE
	win.SetWindowPos(hwnd, nil, 0, 0, 0, 0, FLAGS | win.SWP_NOSIZE | win.SWP_FRAMECHANGED)
	want := [2]i32{i32(math.round(PANEL_W * w.window.scale)), i32(math.round(PANEL_H * w.window.scale))}
	client: win.RECT
	win.GetClientRect(hwnd, &client)
	b := platform.window_bounds(w.window)
	if client.right != want.x || client.bottom != want.y {
		win.SetWindowPos(hwnd, nil, 0, 0, b.z + want.x - client.right, b.w + want.y - client.bottom, FLAGS)
	}
}

@(private)
view_frame_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wp: win.WPARAM, lp: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) -> win.LRESULT {
	w := (^View)(rawptr(uintptr(data)))
	context = w.ctx
	switch msg {
	case win.WM_NCHITTEST:
		hit := win.DefSubclassProc(hwnd, msg, wp, lp)
		return hit == win.HTTOP ? win.HTCAPTION : hit // nothing to resize
	case win.WM_SYSCOMMAND:
		if wp & 0xFFF0 == win.SC_MINIMIZE { // from the taskbar: to the tray, like the button
			view_send(w, {hide = true})
			return 0
		}
	case win.WM_NCLBUTTONDOWN, win.WM_NCRBUTTONDOWN:
		// Windows keeps presses on the title bar to itself; an open list should still close.
		button := wp == win.HTMINBUTTON || wp == win.HTCLOSE
		if !button && len(w.c.overlays) > 0 {
			append(&w.window.events, input.Mouse_Event{pos = {-1, -1}, button = .Left, down = true, clicks = 1}, input.Mouse_Leave{})
			view_tick(w)
		}
	}
	return win.DefSubclassProc(hwnd, msg, wp, lp)
}

// When the next frame or meter reading is due, on platform.now's clock.
@(private)
view_due :: proc(w: ^View) -> f64 {
	if !platform.window_can_draw(w.window) do return v.WAKE_NEVER
	return min(view_frame_due(w), w.meter_at + METER_S)
}

@(private)
view_frame_due :: proc(w: ^View) -> f64 {
	if platform.window_wants_frame(w.window) do return 0
	if w.dirty || w.out.animating || w.out.ambient || w.out.rebuild || vd.uploads_queued(&w.renderer) do return w.retry_at
	return w.out.wake_at
}

@(private)
view_meters :: proc(w: ^View, now: f64) {
	before := w.panel
	s := &w.state
	meter_read(&w.panel, shared.meters_load(&w.link.meters), f32(now - w.meter_at), s.muted || (s.ptt_on && !s.ptt_held))
	w.meter_at = now
	before.peak_hold, before.out_hold = w.panel.peak_hold, w.panel.out_hold // counting down shows nothing
	if w.panel != before do w.dirty = true
}

@(private)
view_tick :: proc(w: ^View) {
	if !w.shown || w.in_tick do return
	w.in_tick = true
	defer w.in_tick = false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	view_pull(w)
	for event in w.window.events {
		#partial switch e in event {
		case input.Close_Event: view_send(w, {close = true})
		case input.Theme_Event:
			w.look = e.look
			w.gamma_monitor = nil
		}
	}
	if w.window.minimized != w.minimized { // Win+D minimizes without WM_SYSCOMMAND
		w.minimized = w.window.minimized
		if w.minimized {
			w.panel.capturing = false // no frame will end it
			view_recording(w)
		} else {
			view_wake(w)
		}
	}
	if !w.minimized {
		now := platform.now()
		if now >= w.meter_at + METER_S do view_meters(w, now)
		if now >= view_frame_due(w) {
			damaged := w.window.damaged
			if events, ok := platform.window_begin_frame(w.window); ok {
				if damaged do w.hash = 0 // Windows lost what it showed: draw it even if it looks the same
				view_frame(w, events)
			}
		}
	}
}

@(private)
view_frame :: proc(w: ^View, events: []input.Event) {
	now := platform.now()
	w.theme = theme_make(w.look.dark, w.look.reduce_motion)
	w.dirty = false

	was := w.state.cfg // the panel changes w.state in place
	m := panel_model(w)
	res := PANEL_NOTHING
	build :: proc(w: ^View, m: ^Panel_Model, res: ^Panel_Result, events: []input.Event, now: f64, again: bool) {
		v.begin(&w.c, {
			events = events, size = {f32(w.window.client.x), f32(w.window.client.y)}, scale = w.window.scale, now = now,
			window_active = w.window.active, theme = &w.theme, reduce_motion = w.look.reduce_motion,
			caret_blink_ms = w.look.caret_blink_ms, again = again,
		}, &w.list)
		panel_view(&w.c, &w.panel, m, res)
		w.out = v.end(&w.c)
	}
	build(w, &m, &res, events, now, true)
	if w.out.rebuild do build(w, &m, &res, nil, now, false)
	when ODIN_DEBUG do assert(w.out.duplicate_ids == 0, "two boxes share an id")

	view_dress(w)
	w.retry_at = view_present(w) ? 0 : now + RETRY_S
	w.link.page = w.panel.page
	view_recording(w) // before the edit, so a new shortcut is registered by the time that returns
	if res == PANEL_NOTHING do return

	cfg := &w.state.cfg
	// Devices go by name: voz's lists may have changed since. The first entry is no name.
	if i := res.capture; i >= 0 do config.name_set(&cfg.devices.capture, i > 0 ? m.capture[i] : "")
	if i := res.playback; i >= 0 do config.name_set(&cfg.devices.playback, i > 0 ? m.playback[i] : "")
	if i := res.monitor_dev; i >= 0 do config.name_set(&cfg.monitor.device, i > 0 ? m.monitor.devices[i] : "")
	if res.hotkey_set do config.hotkey_assign(&cfg.hotkeys, res.hotkey_action, res.hotkey)
	if res.close_to_tray_flip do cfg.close_quits = !cfg.close_quits
	if res.autostart_flip do cfg.start_with_windows = !cfg.start_with_windows
	view_send(w, {
		was = was, now = cfg^, was_muted = w.state.muted, now_muted = w.state.muted != res.mute,
		open_config = res.open_config, hide = res.hide, close = res.close,
	})
}

@(private)
view_send :: proc(w: ^View, e: Edit) {
	e := e
	if e.hide || e.close do view_remember(w) // closing may end voz, and us with it
	if e.open_config do foreground_pass(w.link.host) // or the editor it opens may stay behind us
	edit_send(w.link, w.window.hwnd, &e)
	w.seen, w.dirty = 0, true // show what voz made of it, even if that is nothing
}

@(private)
panel_model :: proc(w: ^View) -> (m: Panel_Model) {
	s := &w.state
	d := &s.devices
	capture, playback := d.capture[:d.capture_count], d.playback[:d.playback_count]
	m = {
		params = &s.cfg.params,
		status = line_text(&s.status), status_kind = s.status_kind, notice = line_text(&s.notice),
		hotkeys = s.cfg.hotkeys, hotkey_taken = s.hotkey_taken,
		muted = s.muted, ptt = s.ptt_on, talking = s.ptt_held,
		close_to_tray = !s.cfg.close_quits, start_with_windows = s.cfg.start_with_windows, autostart_allowed = config.AUTOSTART_ALLOWED,
	}
	m.capture, m.capture_sel = name_list(w.capture_names[:], default_label(w.default_bufs[0][:], capture), capture, &s.cfg.devices.capture)
	m.capture_saved, m.playback_saved = config.name_string(&s.cfg.devices.capture), config.name_string(&s.cfg.devices.playback)
	m.playback, m.playback_sel = name_list(w.playback_names[:], "Auto (VB-Cable)", playback, &s.cfg.devices.playback, cable_count(playback) == 1)
	// The one cable is left out of the list, because Auto is that cable.
	if m.playback_sel < 0 && cable_count(playback) == 1 && audio.is_cable_input(m.playback_saved) do m.playback_sel = 0
	m.monitor = {
		on = &s.cfg.monitor.on, volume_db = &s.cfg.monitor.volume_db,
		status = line_text(&s.monitor_text), status_kind = s.monitor_kind,
		saved = config.name_string(&s.cfg.monitor.device),
	}
	m.monitor.devices, m.monitor.sel = name_list(w.monitor_names[:], default_label(w.default_bufs[1][:], playback), playback, &s.cfg.monitor.device, true)
	return
}

// A dropdown's items: first, then the device names, with the saved one selected: first when no name is
// saved, -1 when the saved device is not in the list, so that picking the first is still a change.
// no_cable leaves out VB-Cable inputs: monitoring into the cable would double the voice in calls.
@(private)
name_list :: proc(buf: []string, first: string, devs: []audio.Device_Info, saved: ^config.Name, no_cable := false) -> (names: []string, sel: int) {
	buf[0] = first
	n := 1
	for &dev in devs {
		name := audio.device_name(&dev)
		if no_cable && audio.is_cable_input(name) do continue
		buf[n] = name
		n += 1
	}
	names = buf[:n]
	want := config.name_string(saved)
	if len(want) == 0 do return
	for name, i in names[1:] do if name == want do return names, i + 1
	return names, -1
}

// "Default (Yeti Stereo Microphone)": the list's first entry, naming what it follows now.
@(private)
default_label :: proc(buf: []u8, devs: []audio.Device_Info) -> string {
	dev := audio.device_default(devs)
	if dev == nil do return "Default"
	n := copy(buf, "Default (")
	name := audio.device_name(dev)
	n += copy(buf[n:], audio.is_cable_input(name) ? "VB-Cable" : device_short(name))
	if n + 1 > len(buf) do return "Default"
	n += copy(buf[n:], ")")
	return string(buf[:n])
}

// With one cable, "Auto (VB-Cable)" is that cable, so the list leaves out its own entry.
@(private)
cable_count :: proc(devs: []audio.Device_Info) -> (n: int) {
	for &dev in devs do if audio.is_cable_input(audio.device_name(&dev)) do n += 1
	return
}

// The parts of a frame Windows needs to know: the title bar, the cursor, light or dark.
@(private)
view_dress :: proc(w: ^View) {
	rects := make([]platform.Hit_Rect, len(w.out.caption), context.temp_allocator)
	for r, i in w.out.caption {
		hit := platform.Hit.Client
		#partial switch r.region {
		case .Caption:  hit = .Caption
		case .Minimize: hit = .Minimize
		case .Close:    hit = .Close
		}
		rects[i] = {{i32(r.rect.x), i32(r.rect.y), i32(r.rect.w), i32(r.rect.h)}, hit}
	}
	platform.window_set_caption(w.window, 0, rects)
	platform.window_set_cursor(w.window, w.out.cursor)
	platform.window_set_dark(w.window, w.theme.dark)
	if monitor := platform.window_monitor(w.window); monitor != w.gamma_monitor {
		w.gamma_monitor = monitor
		w.gamma = w.fonts.raster.gamma(w.fonts.raster.data, monitor)
	}
}

// Draws the list, unless the window already shows it.
@(private)
view_present :: proc(w: ^View) -> (shown: bool) {
	width, height := u32(w.window.client.x), u32(w.window.client.y)
	if width == 0 || height == 0 do return false
	clear := w.theme.colors.window
	content := vd.list_hash(&w.list)
	_, needed := vd.render_needed(&w.renderer, &w.list, width, height, clear, w.gamma, w.hash, content)
	if !needed && !w.swapchain.require_recreate do return false
	for _ in 0 ..< 2 { // the first try may find the swapchain out of date
		cmd := vk.frame_begin(&w.gpu, &w.swapchain, width, height) or_continue
		w.hash = vd.render(&w.renderer, cmd, vk.frame_backbuffer(&w.swapchain), &w.list, clear, w.gamma, content).hash
		platform.window_present(w.window, vk.frame_end_direct, &w.gpu, &w.swapchain, cmd) or_continue
		return true
	}
	w.hash, w.dirty = 0, true
	return false
}
