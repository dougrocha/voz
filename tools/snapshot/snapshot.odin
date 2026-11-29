package snapshot

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import stbi "vendor:stb/image"

import "../../dsp"
import "../../ui"

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: snapshot <out_dir> [scale]")
		os.exit(1)
	}
	out_dir := os.args[1]
	scale: f32 = 2
	if len(os.args) > 2 do scale, _ = strconv.parse_f32(os.args[2])

	Shot :: struct {
		name: string, dark: bool, page: ui.Page, popup: ui.Popup, hover: [2]f32,
		mon: int, // 0 off, 1 playing, 2 refused
		shortcuts: bool, // bindings set, one taken
		muted, capturing: bool, // capturing: Push to talk, Ctrl+Shift held
	}
	shots := []Shot{
		{"main-dark", true, .Main, .None, {-1, -1}, 0, false, false, false},
		{"main-light", false, .Main, .None, {-1, -1}, 0, false, false, false},
		{"main-muted-dark", true, .Main, .None, {-1, -1}, 0, false, true, false},
		{"advanced-dark", true, .Advanced, .None, {-1, -1}, 0, false, false, false},
		{"popup-light", false, .Main, .Playback, {400, 168}, 0, false, false, false},
		{"popup-dark", true, .Main, .Capture, {400, 128}, 0, false, false, false},
		{"monitor-dark", true, .Main, .None, {-1, -1}, 1, false, false, false},
		{"monitor-light", false, .Main, .None, {-1, -1}, 1, false, false, false},
		{"monitor-warn-dark", true, .Main, .None, {-1, -1}, 2, false, false, false},
		{"monitor-popup-dark", true, .Main, .Monitor, {420, 210}, 1, false, false, false},
		{"bypass-hover-light", false, .Main, .None, {420, 22}, 0, false, false, false},
		{"bypassed-dark", true, .Main, .None, {-1, -1}, 0, false, false, false},
		{"link-hover-dark", true, .Main, .None, {300, 324}, 0, false, false, false},
		{"shortcuts-empty-dark", true, .Shortcuts, .None, {-1, -1}, 0, false, false, false},
		{"shortcuts-dark", true, .Shortcuts, .None, {400, 236}, 0, true, false, false},
		{"shortcuts-light", false, .Shortcuts, .None, {-1, -1}, 0, true, false, false},
		{"shortcuts-capture-dark", true, .Shortcuts, .None, {-1, -1}, 0, true, false, true},
		{"shortcuts-capture-light", false, .Shortcuts, .None, {-1, -1}, 0, true, false, true},
	}
	for shot in shots {
		w, h := i32(ui.PANEL_W * scale + 0.5), i32(ui.PANEL_H * scale + 0.5)
		pixels := make([]u32, w * h)
		canvas := ui.Canvas{px = raw_data(pixels), w = w, h = h}
		ui.canvas_full_clip(&canvas)

		gc := new(ui.Glyph_Cache)
		fonts: ui.Fonts
		ui.fonts_init(&fonts, scale)

		u := ui.Ui{c = &canvas, gc = gc, f = &fonts, th = ui.theme_make(shot.dark), s = scale, mx = -1, my = -1}
		panel: ui.Panel
		ui.panel_init(&panel)
		panel.page, panel.popup = shot.page, shot.popup

		params := dsp.params_default()
		params.bypass = shot.name == "bypassed-dark"
		capture := []string{"Default", "Microphone (Yeti Stereo Microphone)", "Headset Microphone (Arctis 7)", "Line In (Realtek(R) Audio)"}
		playback := []string{"VB-Cable (auto)", "CABLE Input (VB-Audio Virtual Cable)", "Speakers (Realtek(R) Audio)", "Headphones (Arctis 7 Game)"}
		model := ui.Panel_Model{
			params = &params, capture = capture, playback = playback,
			capture_sel = 1, playback_sel = 0,
			status = "Sending to VB-Cable", status_kind = .Ok,
			muted = shot.muted,
		}
		if shot.shortcuts {
			model.hotkeys[.Toggle_Bypass] = {{.Ctrl, .Shift}, .B}
			model.hotkeys[.Toggle_Mute] = {{.Ctrl, .Alt}, .M}
			model.hotkeys[.Push_To_Talk] = {{}, .F13}
			model.hotkey_taken[.Toggle_Bypass] = true
			model.ptt = true
		}
		if shot.capturing {
			panel.capturing, panel.capture_action = true, .Push_To_Talk
			u.mods = {.Ctrl, .Shift}
			panel.capture_refused = !shot.dark // light: after a bare letter was refused
		}
		mon_on := shot.mon != 0
		mon_db := dsp.MONITOR_DB_DEFAULT
		model.monitor = {
			on = &mon_on, volume_db = &mon_db,
			devices = []string{"Default", "Speakers (Realtek(R) Audio)", "Headphones (Arctis 7 Game)"}, sel = 2,
		}
		switch shot.mon {
		case 1: model.monitor.status = "On"
		case 2: model.monitor.status, model.monitor.status_kind = "Monitor is VB-Cable: calls would hear it.", .Warn
		}
		// Settle the meter on a talking level.
		for i in 0 ..< 40 {
			model.stats = {in_peak = 0.28, out_peak = 0.33, gate_gain = 1, comp_gr_db = 6, vad = 0.93}
			if i == 10 do model.stats.in_peak = 0.45 // a peak for the hold tick
			model.stats_new, model.dt = true, 1.0 / 30
			ui.panel_frame(&u, &panel, &model)
		}
		// Cost: full redraw vs. a meter tick (clip = meter card only).
		N :: 50
		t0 := time.tick_now()
		for _ in 0 ..< N do ui.panel_frame(&u, &panel, &model)
		full := time.duration_milliseconds(time.tick_since(t0)) / N
		canvas.clip = ui.panel_meter_clip(&u)
		t0 = time.tick_now()
		for _ in 0 ..< N do ui.panel_frame(&u, &panel, &model)
		tick := time.duration_milliseconds(time.tick_since(t0)) / N
		ui.canvas_full_clip(&canvas)
		fmt.printf("%s @%.1fx: full frame %.2f ms, meter tick %.2f ms\n", shot.name, scale, full, tick)

		u.mx, u.my = shot.hover.x, shot.hover.y
		model.stats_new = false
		ui.panel_frame(&u, &panel, &model)

		rgba := make([]u8, w * h * 4)
		for px, i in pixels {
			rgba[i * 4 + 0] = u8(px >> 16)
			rgba[i * 4 + 1] = u8(px >> 8)
			rgba[i * 4 + 2] = u8(px)
			rgba[i * 4 + 3] = 255
		}
		path := strings.clone_to_cstring(fmt.tprintf("%s/voz-%s.png", out_dir, shot.name))
		stbi.write_png(path, w, h, 4, raw_data(rgba), w * 4)
	}
}
