package ui

import "core:math"
import "core:strconv"

import "../config"
import "../dsp"

// The voz window contents. Portable: the platform layer feeds input + a model and presents
// the canvas. Main page = meter + essentials; Advanced page replaces the right column.

PANEL_W :: 640
PANEL_H :: 518

METER_DB_MIN :: f32(-60)
CLIP_WARN_DB :: f32(-3)
HEADER       :: 44

Page :: enum u8 { Main, Advanced, Shortcuts }
Popup :: enum u8 { None, Capture, Playback, Monitor }

Ctl :: enum u32 {
	None,
	Comp_Line, Gate_Line,
	Capture, Playback,
	NS_On, NS_Strength,
	Gate_On, Comp_On, Bypass,
	Input_Gain, Ratio, Makeup, Output_Gain,
	Advanced, Back,
	Minimize, Close,
	Highpass_On, Highpass_Hz,
	EQ0, EQ1, EQ2, EQ3,
	Gate_Release, Comp_Attack, Comp_Release,
	Gate_Voice, Voice_Thresh,
	Limiter_On, Limiter_Ceiling,
	Shortcuts_Nav,
	Mute, Gate_Thresh, Comp_Thresh,
	Popup_Items    = 1000, // + item index
	Monitor_Base   = 2000, // page_monitor.odin: its own ids are Monitor_Base + n
	Shortcuts_Base = 3000, // page_shortcuts.odin: Shortcuts_Base + n
}

Panel :: struct {
	page:   Page,
	popup:  Popup,
	scroll: int,
	// Meter display state (dB), smoothed in the UI so the audio side stays dumb.
	in_db, out_db, gr_db: f32,
	peak_db, peak_hold:   f32,
	vad:          f32,  // < 0: RNNoise not running
	ns_suspended: bool, // overload guard tripped (shown until the user re-enables)
	eq_sel:       int,  // EQ band the Advanced page reads out
	// Shortcuts page: waiting for a key combination for capture_action. The host suspends the
	// global shortcuts meanwhile and feeds keys through Ui.key / Ui.mods.
	capturing:      bool,
	capture_action: config.Hotkey_Action,
	capture_refused: bool, // the last key needs a modifier
}

Panel_Model :: struct {
	params:       ^dsp.Params,
	capture:      []string, // [0] = "Default"
	playback:     []string, // [0] = "VB-Cable (auto)"
	capture_sel:  int,
	playback_sel: int,
	stats:        dsp.Chain_Stats,
	stats_new:    bool, // stats came from a fresh meter read (advance the meter)
	dt:           f32,
	status:       string,
	status_kind:  Status_Kind,
	notice:       string, // shown in place of an Ok status
	monitor:      Monitor_Model,
	hotkeys:      [config.Hotkey_Action]config.Hotkey,
	hotkey_taken: [config.Hotkey_Action]bool, // bound, but another app has it
	muted:        bool, // the Mute switch
	ptt:          bool, // push-to-talk is bound: output is muted unless talking
	talking:      bool, // push-to-talk key held
	close_to_tray:      bool, // closing the window keeps voz in the tray
	start_with_windows: bool,
	autostart_allowed:  bool, // release builds only
}

// The output is silent: muted, or push-to-talk without the key held.
panel_out_muted :: proc "contextless" (m: ^Panel_Model) -> bool {
	return m.muted || (m.ptt && !m.talking)
}

Panel_Result :: struct {
	params:   bool, // params changed: publish + save
	capture:  int,  // new selection or -1
	playback: int,
	monitor:  bool, // monitor on / volume changed
	monitor_dev: int, // new selection or -1
	minimize: bool,
	close:    bool,
	mute:     bool, // the Mute switch was flipped
	hotkey_set: bool, // bind hotkey (unbound = clear) to hotkey_action
	hotkey_action: config.Hotkey_Action,
	hotkey:   config.Hotkey,
	close_to_tray_flip: bool,
	autostart_flip:     bool,
}

panel_init :: proc "contextless" (p: ^Panel) {
	p.in_db, p.out_db, p.peak_db = METER_DB_MIN, METER_DB_MIN, METER_DB_MIN
	p.vad = -1
}

// Physical rect of the meter: the only region redrawn on meter ticks.
panel_meter_clip :: proc "contextless" (ui: ^Ui) -> Clip {
	r := S(ui, meter_card())
	return {i32(r.x) - 2, i32(r.y) - 2, i32(r.x + r.w) + 3, i32(r.y + r.h) + 3}
}

@(private) meter_card :: #force_inline proc "contextless" () -> Rect { return {16, HEADER, 160, PANEL_H - HEADER - 16} }

panel_frame :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model) -> (res: Panel_Result) {
	res.capture, res.playback, res.monitor_dev = -1, -1, -1
	ui_begin(ui)
	th := &ui.th
	fill_rect(ui.c, S(ui, {0, 0, PANEL_W, PANEL_H}), th.bg)

	ui.blocked = p.popup != .None
	bypass, mute: bool
	res.minimize, res.close, bypass, mute = title_bar(ui, m)
	if bypass { m.params.bypass = !m.params.bypass; res.params = true }
	if mute do res.mute = true
	if meter(ui, p, m) do res.params = true

	RX :: 16 + 160 + 12
	RW :: PANEL_W - RX - 16
	cap_anchor  := Rect{RX + 112, HEADER + 10, RW - 112 - 14, 32} // device names need the width
	play_anchor := Rect{RX + 112, HEADER + 50, RW - 112 - 14, 32}

	switch p.page {
	case .Main:
		c, mon := page_main(ui, p, m, RX, RW, cap_anchor, play_anchor)
		res.params |= c
		res.monitor |= mon
	case .Advanced:
		res.params |= page_advanced(ui, p, m, RX, RW)
	case .Shortcuts:
		page_shortcuts(ui, p, m, RX, RW, &res)
	}
	if p.page != .Shortcuts do p.capturing = false

	// Status line. An overload suspension outranks "Running", then mute.
	sy: f32 = PANEL_H - 33 // on the meter card's bottom row
	status, kind := m.status, m.status_kind
	if p.ns_suspended && kind == .Ok {
		status, kind = "Noise suppression paused: CPU overloaded. Toggle it to retry.", .Warn
	} else if len(m.notice) > 0 && kind == .Ok {
		status, kind = m.notice, .Warn
	} else if m.monitor.on != nil && m.monitor.on^ && m.monitor.status_kind != .Ok && len(m.monitor.status) > 0 && kind == .Ok {
		status, kind = m.monitor.status, m.monitor.status_kind
	}
	ink := kind == .Ok ? th.faint : (kind == .Warn ? th.amber : th.red)
	nav_w: f32 = 0
	if p.page == .Main {
		// The other pages, right aligned on the status row.
		w_sc := nav_width(ui, "Settings")
		w_ad := nav_width(ui, "Advanced")
		nav_w = w_sc + w_ad
		nav_link(ui, u32(Ctl.Advanced), RX + RW - nav_w + 8, sy, "Advanced", &p.page, .Advanced)
		nav_link(ui, u32(Ctl.Shortcuts_Nav), RX + RW - w_sc + 8, sy, "Settings", &p.page, .Shortcuts)
	}
	label(ui, &ui.f.caption, RX, sy, status, ink, .Left, RW - nav_w - 8)

	// Popup last: drawn on top, owns input while open.
	if p.popup != .None {
		items, sel, anchor := m.capture, m.capture_sel, cap_anchor
		#partial switch p.popup {
		case .Playback: items, sel, anchor = m.playback, m.playback_sel, play_anchor
		case .Monitor:  items, sel, anchor = m.monitor.devices, m.monitor.sel, monitor_anchor(RX, RW)
		}
		picked, close := list_popup(ui, u32(Ctl.Popup_Items), anchor, items, sel, &p.scroll, PANEL_H - 8, device_short)
		if picked >= 0 && picked != sel {
			#partial switch p.popup {
			case .Capture:  res.capture = picked
			case .Playback: res.playback = picked
			case .Monitor:  res.monitor_dev = picked
			}
		}
		if close do p.popup = .None
	}
	ui.blocked = false
	ui_end(ui)
	return
}

panel_caption_hit :: proc "contextless" (x, y: f32) -> bool {
	return y >= 0 && y < HEADER && x < title_button_rect(.Bypass).x
}

@(private) Title_Button :: enum u8 { Bypass, Mute }

// Bypass and Mute, left of the caption buttons.
@(private)
title_button_rect :: proc "contextless" (b: Title_Button) -> Rect {
	W :: 66
	x := caption_rect(.Minimize).x - 16 - W
	if b == .Bypass do x -= W + 4
	return {x, 9, W, HEADER - 18}
}

@(private)
title_button :: proc(ui: ^Ui, id: u32, r: Rect, text: string, on: bool, on_col: Color, half := false) -> bool {
	th := &ui.th
	it := interact(ui, id, r)
	// Bare text like the caption buttons while off, filled while on. half: on because of
	// something else (push-to-talk), so only tinted.
	ink := th.text
	switch {
	case on:
		fill_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, it.hover ? mix(on_col, th.bg, 0.12) : on_col)
		ink = on_col == th.text ? th.on_accent : rgb(255, 255, 255)
	case half:
		fill_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, with_alpha(on_col, it.hover ? 0.24 : 0.16))
		stroke_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, max(1, ui.s), on_col)
		ink = on_col
	case it.hover:
		fill_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, th.ctrl_hover)
	}
	label(ui, &ui.f.body, r.x + r.w / 2, r.y + r.h / 2, text, ink, .Center)
	return it.clicked
}

@(private)
caption_rect :: proc "contextless" (b: Caption_Button) -> Rect {
	W :: 40
	x := f32(PANEL_W - 8 - W)
	if b == .Minimize do x -= W
	return {x, 6, W, HEADER - 12}
}

@(private)
title_bar :: proc(ui: ^Ui, m: ^Panel_Model) -> (minimize, close, bypass, mute: bool) {
	th := &ui.th
	cy: f32 = HEADER * 0.5
	bars := [3]f32{8, 14, 10}
	for h, i in bars {
		x := 18 + f32(i) * 5
		fill_rrect(ui.c, S(ui, {x, cy - h / 2, 3, h}), 1.5 * ui.s, th.accent)
	}
	label(ui, &ui.f.title, 40, cy, "voz", th.text)
	bypass = title_button(ui, u32(Ctl.Bypass), title_button_rect(.Bypass), "Bypass", m.params.bypass, th.text)
	// Solid red when muted; tinted while push-to-talk holds the output silent.
	mute = title_button(ui, u32(Ctl.Mute), title_button_rect(.Mute), "Mute", m.muted, th.red, panel_out_muted(m))
	minimize = caption_button(ui, u32(Ctl.Minimize), caption_rect(.Minimize), .Minimize)
	close    = caption_button(ui, u32(Ctl.Close), caption_rect(.Close), .Close)
	return
}

// Closes a popup / leaves Advanced. Returns false if there was nothing to close (Esc hides).
panel_escape :: proc "contextless" (p: ^Panel) -> bool {
	if p.popup != .None { p.popup = .None; return true }
	if p.capturing { p.capturing = false; return true }
	if p.page != .Main { p.page = .Main; return true }
	return false
}

@(private)
page_main :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32, cap_anchor, play_anchor: Rect) -> (changed, mon: bool) {
	th := &ui.th
	pr := m.params
	mm := &m.monitor
	y: f32 = HEADER

	mon_anchor := monitor_anchor(RX, RW)
	card(ui, {RX, y, RW, 132})
	label(ui, &ui.f.body, RX + 16, cap_anchor.y + 16, "Microphone", th.text)
	label(ui, &ui.f.body, RX + 16, play_anchor.y + 16, "Output", th.text)
	label(ui, &ui.f.body, RX + 16, mon_anchor.y + 16, "Monitor", th.text)
	if dropdown(ui, u32(Ctl.Capture), cap_anchor, device_short(m.capture[m.capture_sel])) { p.popup = .Capture; p.scroll = max(m.capture_sel - 3, 0) }
	if dropdown(ui, u32(Ctl.Playback), play_anchor, device_short(m.playback[m.playback_sel])) { p.popup = .Playback; p.scroll = max(m.playback_sel - 3, 0) }
	if dropdown(ui, monitor_id(.Device), mon_anchor, device_short(mm.devices[mm.sel])) { p.popup = .Monitor; p.scroll = max(mm.sel - 3, 0) }
	if mm.on^ && mm.status_kind != .Ok && len(mm.status) > 0 {
		stroke_rrect(ui.c, S(ui, mon_anchor), CTRL_RADIUS * ui.s, max(1, ui.s), mm.status_kind == .Warn ? th.amber : th.red) // the cause of the warning below
	}
	y += 132 + 8

	// The chain in signal order, one row each: name, amount, switch. Last: hear yourself.
	// Bypass skips the chain, so its rows dim.
	ROW :: 40
	live := !pr.bypass
	card(ui, {RX, y, RW, 7 * ROW})
	for i in 1 ..< 7 do fill_rect(ui.c, S(ui, {RX + 16, y + f32(i) * ROW, RW - 32, 1}), th.card_line)
	cy := y + ROW / 2
	changed |= slider_row(ui, .Input_Gain, RX, RW, cy, "Input gain", &pr.input_gain_db, -24, 24, 0.5, " dB", live); cy += ROW
	if switch_row(ui, .NS_On, RX, RW, cy, "Noise suppression", &pr.ns_on) {
		changed = true
		if pr.ns_on do p.ns_suspended = false // re-enabling clears the overload notice
	}
	changed |= row_slider(ui, .NS_Strength, RX, RW, cy, &pr.ns_strength, 0, 1, 0.05, "%", live && pr.ns_on, 100); cy += ROW
	changed |= switch_row(ui, .Gate_On, RX, RW, cy, "Gate", &pr.gate_on)
	changed |= row_slider(ui, .Gate_Thresh, RX, RW, cy, &pr.gate_thresh_db, METER_DB_MIN, 0, 1, " dB", live && pr.gate_on); cy += ROW
	changed |= switch_row(ui, .Comp_On, RX, RW, cy, "Compressor", &pr.comp_on)
	changed |= row_slider(ui, .Comp_Thresh, RX, RW, cy, &pr.comp_thresh_db, METER_DB_MIN, 0, 1, " dB", live && pr.comp_on); cy += ROW
	changed |= slider_row(ui, .Output_Gain, RX, RW, cy, "Output gain", &pr.output_gain_db, -24, 24, 0.5, " dB", live); cy += ROW
	changed |= switch_row(ui, .Limiter_On, RX, RW, cy, "Limiter", &pr.limiter_on)
	changed |= row_slider(ui, .Limiter_Ceiling, RX, RW, cy, &pr.limiter_ceiling_db, -12, 0, 0.5, " dB", live && pr.limiter_on); cy += ROW
	mon |= switch_row(ui, Ctl(monitor_id(.On)), RX, RW, cy, "Hear yourself", mm.on)
	mon |= row_slider(ui, Ctl(monitor_id(.Volume)), RX, RW, cy, mm.volume_db, dsp.MONITOR_DB_MIN, dsp.MONITOR_DB_MAX, 0.5, " dB", mm.on^)
	return
}

// "Microphone (Yeti Stereo Microphone)" shows as "Yeti Stereo Microphone": Windows wraps the
// device's own name in a generic one. Lists keep the full name.
@(private)
device_short :: proc "contextless" (name: string) -> string {
	GENERIC :: [?]string{"Microphone", "Microphone Array", "Headset Microphone", "Speakers", "Headphones", "Headset", "Headset Earphone", "Line In", "Line", "Digital Audio"}
	if len(name) < 4 || name[len(name) - 1] != ')' do return name
	for g in GENERIC {
		if len(name) > len(g) + 3 && name[:len(g)] == g && name[len(g):len(g) + 2] == " (" do return name[len(g) + 2:len(name) - 1]
	}
	return name
}

// A quiet text button that opens a page; x is its right edge minus 12.
@(private)
nav_link :: proc(ui: ^Ui, id: u32, x, cy: f32, text: string, page: ^Page, to: Page) {
	th := &ui.th
	w := nav_width(ui, text)
	r := Rect{x - 12, cy - 14, w, 28}
	it := interact(ui, id, r)
	if it.hover do fill_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, it.held ? th.ctrl_press : th.ctrl_hover)
	label(ui, &ui.f.body, x, cy, text, it.hover ? th.text : th.sub)
	if it.clicked do page^ = to
}

@(private)
nav_width :: proc(ui: ^Ui, text: string) -> f32 { return text_width(ui.gc, &ui.f.body, text) / ui.s + 24 }

// Every settings row shares one grid: name at the left, then a slider, its value, and a switch
// at the right edge. Rows without a switch leave that column empty so the values line up.
@(private) ROW_SLIDER_X :: 148 // from RX
@(private) ROW_VALUE_R  :: 66  // value's right edge, from the card's right edge
@(private) ROW_SLIDER_R :: 126 // slider's right end, from the card's right edge

@(private)
row_label :: proc(ui: ^Ui, RX, cy: f32, name: string, enabled := true) {
	label(ui, &ui.f.body, RX + 16, cy, name, enabled ? ui.th.text : ui.th.disabled, .Left, ROW_SLIDER_X - 24)
}

// Name plus a switch at the right edge.
@(private)
switch_row :: proc(ui: ^Ui, id: Ctl, RX, RW, cy: f32, name: string, v: ^bool) -> bool {
	row_label(ui, RX, cy, name)
	return toggle(ui, u32(id), RX + RW - 16 - 32, cy, "", v)
}

@(private)
row_slider :: proc(ui: ^Ui, id: Ctl, RX, RW, cy: f32, v: ^f32, lo, hi, step: f32, unit: string, enabled := true, display_mul: f32 = 1) -> bool {
	th := &ui.th
	x0 := RX + ROW_SLIDER_X
	changed := slider(ui, u32(id), {x0, cy - 12, RX + RW - ROW_SLIDER_R - x0, 24}, v, lo, hi, step, enabled)
	num: [32]u8
	txt: [40]u8
	n := copy(txt[:], num_text(num[:], v^ * display_mul, step * display_mul < 1 ? 1 : 0))
	n += copy(txt[n:], unit)
	label(ui, &ui.f.body, RX + RW - ROW_VALUE_R, cy, string(txt[:n]), enabled ? th.sub : th.disabled, .Right)
	return changed
}

@(private)
page_advanced :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32) -> bool {
	th := &ui.th
	pr := m.params
	changed := false
	if back_header(ui, u32(Ctl.Back), RX, HEADER + 16, "Advanced") do p.page = .Main

	ROW     :: 28
	GRAPH_H :: 90
	y: f32 = HEADER + 40
	card(ui, {RX, y, RW, 40 + GRAPH_H + 34})
	cy := y + 20
	changed |= switch_row(ui, .Highpass_On, RX, RW, cy, "High-pass", &pr.highpass_on)
	changed |= row_slider(ui, .Highpass_Hz, RX, RW, cy, &pr.highpass_hz, 20, 300, 5, " Hz", pr.highpass_on)

	graph := Rect{RX + 16, y + 40, RW - 32, GRAPH_H}
	if pr.eq[p.eq_sel].kind == .Off do for b, i in pr.eq do if b.kind != .Off { p.eq_sel = i; break }
	changed |= eq_graph(ui, graph, pr, &p.eq_sel)
	ry := graph.y + graph.h + 17
	eq_readout(ui, RX + 16, ry, pr.eq[p.eq_sel], p.eq_sel)
	y += 40 + GRAPH_H + 34 + 8

	// Gate detail, then compressor detail, split by a hairline.
	card(ui, {RX, y, RW, 7 * ROW + 16})
	fill_rect(ui.c, S(ui, {RX + 16, y + 8 + 3 * ROW, RW - 32, 1}), th.card_line)
	cy = y + 4 + ROW / 2
	if switch_row(ui, .Gate_Voice, RX, RW, cy, "Voice detection", &pr.gate_voice) {
		changed = true
		if pr.gate_voice do p.ns_suspended = false
	}
	cy += ROW
	changed |= slider_row(ui, .Voice_Thresh, RX, RW, cy, "Strictness", &pr.gate_voice_thresh, 0.05, 0.95, 0.05, "%", pr.gate_on && pr.gate_voice, 100); cy += ROW
	changed |= slider_row(ui, .Gate_Release, RX, RW, cy, "Gate release", &pr.gate_release_ms, 10, 1000, 10, " ms", pr.gate_on); cy += ROW
	cy += 8
	changed |= slider_row(ui, .Ratio, RX, RW, cy, "Comp ratio", &pr.comp_ratio, 1, 10, 0.1, ":1", pr.comp_on); cy += ROW
	changed |= slider_row(ui, .Makeup, RX, RW, cy, "Comp makeup", &pr.comp_makeup_db, 0, 24, 0.5, " dB", pr.comp_on); cy += ROW
	changed |= slider_row(ui, .Comp_Attack, RX, RW, cy, "Comp attack", &pr.comp_attack_ms, 0.5, 100, 0.5, " ms", pr.comp_on); cy += ROW
	changed |= slider_row(ui, .Comp_Release, RX, RW, cy, "Comp release", &pr.comp_release_ms, 10, 1000, 10, " ms", pr.comp_on); cy += ROW
	return changed
}

// Label | slider | value, one row centered on cy.
@(private)
slider_row :: proc(ui: ^Ui, id: Ctl, RX, RW, cy: f32, name: string, v: ^f32, lo, hi, step: f32, unit: string, enabled := true, display_mul: f32 = 1) -> bool {
	row_label(ui, RX, cy, name, enabled)
	return row_slider(ui, id, RX, RW, cy, v, lo, hi, step, unit, enabled, display_mul)
}

@(private)
meter :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model) -> (changed: bool) {
	th := &ui.th
	pr := m.params
	if m.stats_new do meter_advance(p, m.stats, m.dt)
	if panel_out_muted(m) do p.out_db = METER_DB_MIN // drop now instead of falling for seconds

	cr := meter_card()
	card(ui, cr)

	// Voice indicator for the voice gate: RNNoise thinks you're talking.
	if p.vad >= 0 && pr.gate_voice && pr.gate_on {
		talking := p.vad >= pr.gate_voice_thresh
		rx := cr.x + cr.w - 14
		label(ui, &ui.f.small_strong, rx, cr.y + 16, "VOICE", talking ? th.green : th.faint, .Right)
	}

	top, bot := cr.y + 34, cr.y + cr.h - 30
	ydb :: proc(top, bot, db: f32) -> f32 { return top + (bot - top) * clamp(db / METER_DB_MIN, 0, 1) }
	IN_X :: f32(16 + 38); BAR_W :: f32(17)
	GR_X :: IN_X + BAR_W + 10; GR_W :: f32(6)
	OUT_X :: GR_X + GR_W + 10
	PILL_X :: OUT_X + BAR_W + 6

	for db := f32(0); db >= METER_DB_MIN; db -= 10 {
		num: [8]u8
		y := ydb(top, bot, db)
		label(ui, &ui.f.small, IN_X - 10, y, num_text(num[:], db, 0), th.faint, .Right)
		fill_rect(ui.c, S(ui, {IN_X - 6, y - 0.5, 3, 1}), th.disabled)
	}

	gate_db := pr.gate_on ? pr.gate_thresh_db : METER_DB_MIN
	// Neutral bars; brighter above the compressor threshold, red only near clipping.
	lit := mix(th.meter_bg, th.text, 0.72)
	hot := th.text
	seg_bar(ui, IN_X, BAR_W, top, bot, p.in_db, p.peak_db, gate_db, pr.comp_on ? pr.comp_thresh_db : 1, lit, hot)
	seg_bar(ui, OUT_X, BAR_W, top, bot, p.out_db, METER_DB_MIN, METER_DB_MIN, 1, lit, hot)

	// Gain reduction hangs down from the top, in segments like the bars.
	gr_bar(ui, GR_X, GR_W, top, bot, p.gr_db)

	// Threshold lines. Gate first so the compressor line wins when they overlap.
	changed |= threshold(ui, .Gate_Line, &pr.gate_thresh_db, top, bot, IN_X, PILL_X, "G", pr.gate_on)
	changed |= threshold(ui, .Comp_Line, &pr.comp_thresh_db, top, bot, IN_X, PILL_X, "C", pr.comp_on)

	lg := cr.y + cr.h - 15
	label(ui, &ui.f.small_strong, IN_X + BAR_W / 2, lg, "IN", th.sub, .Center)
	label(ui, &ui.f.small_strong, GR_X + GR_W / 2, lg, "GR", th.sub, .Center)
	out_text, out_ink := "OUT", th.sub
	if m.params.bypass do out_ink = th.text
	if panel_out_muted(m) do out_text, out_ink = m.muted ? "OUT" : "PTT", th.red
	label(ui, &ui.f.small_strong, OUT_X + BAR_W / 2, lg, out_text, out_ink, .Center)
	return
}

@(private)
seg_bar :: proc(ui: ^Ui, x, w, top, bot, level_db, peak_db, dim_db, hot_db: f32, base, hot: Color) {
	th := &ui.th
	s := ui.s
	fill_rrect(ui.c, S(ui, {x - 2, top - 2, w + 4, bot - top + 4}), 4 * s, th.meter_bg)

	pitch := max(math.round(4 * s), 3)
	gap   := max(math.round(s), 1)
	x0, x1 := math.round(x * s), math.round((x + w) * s)
	ptop, pbot := top * s, bot * s
	seg_db := -METER_DB_MIN * pitch / (pbot - ptop)
	unlit := mix(th.meter_bg, th.text, th.dark ? 0.04 : 0.05)
	show_peak := peak_db > METER_DB_MIN + 0.5

	for y1 := math.round(pbot); y1 - pitch + gap >= ptop - 0.5; y1 -= pitch {
		y0 := y1 - pitch + gap
		center_db := METER_DB_MIN * ((y0 + y1) * 0.5 - ptop) / (pbot - ptop)
		col := unlit
		if center_db <= level_db do col = center_db >= CLIP_WARN_DB ? th.red : (center_db >= hot_db ? hot : base)
		if show_peak && center_db <= peak_db && center_db > peak_db - seg_db do col = th.text
		if center_db < dim_db do col = mix(th.meter_bg, col, col == unlit ? 0.5 : 0.4)
		fill_rect(ui.c, {x0, y0, x1 - x0, y1 - y0}, col)
	}
}

@(private)
threshold :: proc(ui: ^Ui, id: Ctl, db: ^f32, top, bot, bx, px: f32, tag: string, on: bool) -> bool {
	th := &ui.th
	y := top + (bot - top) * clamp(db^ / METER_DB_MIN, 0, 1)
	PW, PH :: f32(50), f32(20)
	hit := Rect{bx - 4, y - 7, px + PW - bx + 4, 14}
	it := interact(ui, u32(id), hit)
	if it.hover || it.held do ui.cursor = .Resize_NS

	changed := false
	if it.held {
		v := clamp(math.round((ui.my - top) / (bot - top) * METER_DB_MIN * 2) / 2, METER_DB_MIN, 0)
		if v != db^ { db^ = v; changed = true; y = top + (bot - top) * (v / METER_DB_MIN) }
	} else if it.hover && ui.wheel != 0 {
		db^ = clamp(db^ + ui.wheel * 0.5, METER_DB_MIN, 0)
		changed = true
	}

	// Quiet at rest, solid while you hover or drag it.
	active := it.hover || it.held
	line := on ? th.sub : th.disabled
	thick: f32 = active ? 2 : 1
	fill_rect(ui.c, S(ui, {bx - 4, y - thick / 2, px - bx + 4, thick}), active ? th.text : line)
	pill := Rect{px, y - PH / 2, PW, PH}
	if active do fill_shadow(ui.c, S(ui, {pill.x, pill.y + 2, pill.w, pill.h}), PH / 2 * ui.s, 6 * ui.s, th.shadow)
	fill_rrect(ui.c, S(ui, pill), PH / 2 * ui.s, active ? th.text : th.ctrl_hover)
	ink := active ? th.on_accent : (on ? th.text : th.faint)
	label(ui, &ui.f.small_strong, px + 9, y, tag, with_alpha(ink, 0.6))
	num: [16]u8
	is_whole := db^ == math.floor(db^)
	label(ui, &ui.f.small_strong, px + PW - 9, y, num_text(num[:], db^, is_whole ? 0 : 1), ink, .Right)
	return changed
}

// Fast attack, ~24 dB/s fall, 1 s peak hold.
@(private)
meter_advance :: proc(p: ^Panel, s: dsp.Chain_Stats, dt: f32) {
	to_db :: proc(x: f32) -> f32 { return x > 0.001 ? max(20 * math.log10(x), METER_DB_MIN) : METER_DB_MIN }
	fall := 24 * dt
	in_db := to_db(s.in_peak)
	out_db := to_db(s.out_peak)
	p.in_db = max(in_db, p.in_db - fall)
	p.out_db = max(out_db, p.out_db - fall)
	p.gr_db = max(s.comp_gr_db + s.limiter_gr_db, p.gr_db - 2 * fall) // total: compressor + limiter
	p.vad = s.vad
	if s.ns_suspended do p.ns_suspended = true
	if in_db >= p.peak_db {
		p.peak_db, p.peak_hold = in_db, 1
	} else {
		p.peak_hold -= dt
		if p.peak_hold <= 0 do p.peak_db = max(p.peak_db - fall, METER_DB_MIN)
	}
}

// Fixed-point text without strconv's forced '+' sign.
num_text :: proc(buf: []u8, v: f32, decimals: int) -> string {
	k := math.pow(f32(10), f32(decimals))
	r := drop_negative_zero(math.round(v * k) / k)
	s := strconv.write_float(buf, f64(r), 'f', decimals, 32)
	return len(s) > 0 && s[0] == '+' ? s[1:] : s
}

@(private)
drop_negative_zero :: #force_inline proc "contextless" (v: f32) -> f32 {
	return v == 0 ? 0 : v
}

@(private)
gr_bar :: proc(ui: ^Ui, x, w, top, bot, gr_db: f32) {
	th := &ui.th
	s := ui.s
	fill_rrect(ui.c, S(ui, {x - 1, top - 2, w + 2, bot - top + 4}), 3 * s, th.meter_bg)
	pitch := max(math.round(4 * s), 3)
	gap   := max(math.round(s), 1)
	x0, x1 := math.round(x * s), math.round((x + w) * s)
	depth := top * s + (bot - top) * s * clamp(gr_db / -METER_DB_MIN, 0, 1)
	for y0 := math.round(top * s); y0 + pitch - gap < depth; y0 += pitch {
		fill_rect(ui.c, {x0, y0, x1 - x0, pitch - gap}, th.sub)
	}
}

// Buttons that sit on the window background: card coloured in light so they don't vanish.
@(private)
button_rest :: #force_inline proc "contextless" (th: ^Theme) -> Color { return th.dark ? th.ctrl : th.card }
