package snapshot

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"

import "../../dsp"
import "../../ui"
import vd "veil:draw"
import vk "veil:graphics/backend"
import "veil:input"
import txt "veil:text"
import v "veil:ui"
import "veil:uitest"

// Draws every page to PNGs through veil's real renderer, without a window or audio.

FORMAT  :: vk.Format.Bgra8_Unorm
SETTLED :: 1.0 // seconds between frames: every fade has ended

Shot :: struct {
	name:  string,
	page:  ui.Page,
	light: bool,
	hover: [2]f32, // where the mouse is; 0, 0 for nowhere
	click: bool,
	monitor: enum { Off, Playing, Refused },
	bound: bool, // shortcuts set, one taken by another app
	muted, bypassed: bool,
	keys:  []input.Key_Event,
}

SHIFT_B    := []input.Key_Event{{key = .Shift, down = true, mods = {.Shift}}, {key = .B, down = true, mods = {.Shift}}}
CTRL_SHIFT := []input.Key_Event{{key = .Ctrl, down = true, mods = {.Ctrl}}, {key = .Shift, down = true, mods = {.Ctrl, .Shift}}}

shots := []Shot{
	{name = "main-dark"},
	{name = "main-light", light = true},
	{name = "main-muted-dark", muted = true},
	{name = "main-ptt-light", light = true, bound = true},
	{name = "main-bypassed-dark", bypassed = true},
	{name = "main-link-hover-dark", hover = {250, 402}},
	{name = "main-output-list-light", light = true, hover = {460, 140}, click = true},
	{name = "main-microphone-list-dark", hover = {460, 100}, click = true},
	{name = "monitor-dark", monitor = .Playing},
	{name = "monitor-light", light = true, monitor = .Playing},
	{name = "monitor-refused-dark", monitor = .Refused},
	{name = "eq-dark", page = .EQ},
	{name = "eq-light", page = .EQ, light = true},
	{name = "advanced-dark", page = .Advanced},
	{name = "advanced-light", page = .Advanced, light = true},
	{name = "settings-dark", page = .Settings, bound = true, hover = {400, 176}},
	{name = "settings-light", page = .Settings, light = true},
	{name = "settings-capture-dark", page = .Settings, bound = true, hover = {400, 200}, click = true, keys = CTRL_SHIFT},
	{name = "settings-refused-light", page = .Settings, bound = true, light = true, hover = {400, 200}, click = true, keys = SHIFT_B},
}

Stage :: struct {
	c:     v.Context,
	list:  vd.List,
	theme: v.Theme,
	panel: ui.Panel,
	model: ui.Panel_Model,
	size:  [2]f32,
	scale: f32,
	now:   f64,
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: snapshot <out_dir> [scale]")
		os.exit(2)
	}
	scale: f32 = 2
	if len(os.args) > 2 do scale, _ = strconv.parse_f32(os.args[2])
	os.make_directory_all(os.args[1])

	gpu: vk.Context
	fonts: txt.System
	renderer: vd.Renderer
	loader, found := vk.vulkan_loader_win32()
	if !found || !vk.instance_init(&gpu, {app_name = "voz snapshot", loader = loader}) || !vk.device_init(&gpu, {profile = .UI, prefer = .Low_Power}) {
		fmt.eprintln("no Vulkan 1.3 device")
		os.exit(1)
	}
	if _, _, ok := txt.dwrite_system_init(&fonts, .Grayscale, {}, "en-us"); !ok do os.exit(1)
	if !vd.renderer_init(&renderer, {ctx = &gpu, text = &fonts, target_format = FORMAT, grayscale = true}) do os.exit(1)

	w, h := u32(math.round(ui.PANEL_W * scale)), u32(math.round(ui.PANEL_H * scale))
	target := vk.render_target_create(&gpu, {w, h, 1}, FORMAT, {.ColorAttachment, .TransferSrc})
	for &shot in shots {
		st := new(Stage)
		v.init(&st.c, &fonts)
		st.size, st.scale, st.now = {f32(w), f32(h)}, scale, 10
		stage_play(st, &shot)

		// The first draws upload glyphs, so go on until nothing is left to upload.
		for i := 0; i < 3 || vd.uploads_queued(&renderer); i += 1 {
			cmd := vk.frame_begin_offscreen(&gpu)
			vd.render(&renderer, cmd, target, &st.list, st.theme.colors.window, txt.DWRITE_DEFAULT_GAMMA)
			vk.frame_end_offscreen(&gpu, cmd)
		}
		v.destroy(&st.c)
		vd.list_destroy(&st.list)

		path := fmt.tprintf("%s/voz-%s.png", os.args[1], shot.name)
		if !uitest.write_png(path, {width = int(w), height = int(h), pixels = vk.image_read_rgba8(&gpu, target)}) {
			fmt.eprintln("couldn't write", path)
			os.exit(1)
		}
		fmt.println(path)
	}
}

// Runs the panel until the picture the shot asks for has settled in st.list.
stage_play :: proc(st: ^Stage, shot: ^Shot) {
	st.theme = ui.theme_make(!shot.light)
	ui.panel_init(&st.panel)
	st.panel.page = shot.page
	params := dsp.params_default()
	params.bypass = shot.bypassed
	mon_on, mon_db := shot.monitor != .Off, dsp.MONITOR_DB_DEFAULT
	m := &st.model
	m^ = {
		params = &params,
		capture = {"Default (Yeti Stereo Microphone)", "Microphone (Yeti Stereo Microphone)", "Headset Microphone (Arctis 7)", "Line In (Realtek(R) Audio)"},
		playback = {"Auto (VB-Cable)", "Speakers (Realtek(R) Audio)", "Headphones (Arctis 7 Game)"},
		capture_sel = 1,
		status = "Sending to VB-Cable",
		muted = shot.muted,
		close_to_tray = true,
		autostart_allowed = true, // as shipped
	}
	m.monitor = {on = &mon_on, volume_db = &mon_db, devices = {"Default (Arctis 7 Game)", "Speakers (Realtek(R) Audio)", "Headphones (Arctis 7 Game)"}, sel = 2}
	if shot.monitor == .Refused {
		m.monitor.status, m.monitor.status_kind = "Paused: monitor is VB-Cable, calls would hear you", .Warn
		m.monitor.devices, m.monitor.sel = {"Default (VB-Cable)"}, 0
	}
	if shot.bound {
		m.hotkeys = {.Toggle_Bypass = {{.Ctrl, .Shift}, .B}, .Toggle_Mute = {{.Ctrl, .Alt}, .M}, .Push_To_Talk = {{}, .F13}}
		m.hotkey_taken[.Toggle_Bypass] = true
		m.ptt = true
	}
	// Settle the meter on a talking level, with a peak for the hold tick.
	for i in 0 ..< 40 {
		ui.meter_read(&st.panel, {in_peak = i == 10 ? 0.45 : 0.28, out_peak = 0.33, comp_gr_db = 6, vad = 0.93}, 1.0 / 30, ui.panel_out_muted(m))
	}

	step(st)
	if shot.hover != {} {
		at := shot.hover * st.scale
		step(st, input.Mouse_Move{pos = at})
		if shot.click {
			step(st, input.Mouse_Event{pos = at, button = .Left, down = true, clicks = 1})
			step(st, input.Mouse_Event{pos = at, button = .Left, clicks = 1})
		}
		for k in shot.keys do step(st, k)
	}
	for _ in 0 ..< 3 do step(st)
}

step :: proc(st: ^Stage, events: ..input.Event) {
	st.now += SETTLED
	res := ui.PANEL_NOTHING
	for pass in 0 ..< 2 {
		v.begin(&st.c, {
			events = pass == 0 ? events : nil, size = st.size, scale = st.scale, now = st.now,
			window_active = true, theme = &st.theme, again = pass == 0,
		}, &st.list)
		ui.panel_view(&st.c, &st.panel, &st.model, &res)
		if !v.end(&st.c).rebuild do break
	}
}
