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

Page :: enum u8 { Main, Advanced, Monitor, Shortcuts }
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
	Monitor_Nav, Shortcuts_Nav,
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
	res.minimize, res.close = title_bar(ui)
	if meter(ui, p, m) do res.params = true

	RX :: 16 + 160 + 12
	RW :: PANEL_W - RX - 16
	cap_anchor  := Rect{RX + 112, HEADER + 10, RW - 112 - 14, 32}
	play_anchor := Rect{RX + 112, HEADER + 50, RW - 112 - 14, 32}

	switch p.page {
	case .Main:
		res.params |= page_main(ui, p, m, RX, RW, cap_anchor, play_anchor)
	case .Advanced:
		res.params |= page_advanced(ui, p, m, RX, RW)
	case .Monitor:
		res.monitor |= page_monitor(ui, p, m, RX, RW)
	case .Shortcuts:
		page_shortcuts(ui, p, m, RX, RW, &res)
	}
	if p.page != .Shortcuts do p.capturing = false

	// Status line. An overload suspension outranks "Running", then mute.
	sy: f32 = PANEL_H - 22
	status, kind := m.status, m.status_kind
	ptt_buf: [96]u8
	if p.ns_suspended && kind == .Ok {
		status, kind = "Noise suppression paused: CPU overloaded. Toggle it to retry.", .Warn
	} else if m.muted && kind == .Ok {
		status, kind = "Muted: nothing goes out.", .Warn
	} else if len(m.notice) > 0 && kind == .Ok {
		status, kind = m.notice, .Warn
	} else if m.ptt && kind == .Ok {
		if m.talking {
			status = "Push-to-talk: talking."
		} else {
			hk_buf: [64]u8
			n := copy(ptt_buf[:], "Push-to-talk: hold ")
			n += copy(ptt_buf[n:], hotkey_text(m.hotkeys[.Push_To_Talk], hk_buf[:]))
			n += copy(ptt_buf[n:], " to talk.")
			status, kind = string(ptt_buf[:n]), .Warn
		}
	}
	dot := kind == .Ok ? th.green : (kind == .Warn ? th.amber : th.red)
	fill_circle(ui.c, (RX + 20) * ui.s, sy * ui.s, 4 * ui.s, dot)
	label(ui, &ui.f.caption, RX + 32, sy, status, th.sub, .Left, RW - 40)

	// Popup last: drawn on top, owns input while open.
	if p.popup != .None {
		items, sel, anchor := m.capture, m.capture_sel, cap_anchor
		#partial switch p.popup {
		case .Playback: items, sel, anchor = m.playback, m.playback_sel, play_anchor
		case .Monitor:  items, sel, anchor = m.monitor.devices, m.monitor.sel, monitor_anchor(RX, RW)
		}
		picked, close := list_popup(ui, u32(Ctl.Popup_Items), anchor, items, sel, &p.scroll, PANEL_H - 8)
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
	return y >= 0 && y < HEADER && x < caption_rect(.Minimize).x
}

@(private)
caption_rect :: proc "contextless" (b: Caption_Button) -> Rect {
	W :: 40
	x := f32(PANEL_W - 8 - W)
	if b == .Minimize do x -= W
	return {x, 6, W, HEADER - 12}
}

@(private)
title_bar :: proc(ui: ^Ui) -> (minimize, close: bool) {
	th := &ui.th
	cy: f32 = HEADER * 0.5
	bars := [3]f32{8, 14, 10}
	for h, i in bars {
		x := 18 + f32(i) * 5
		fill_rrect(ui.c, S(ui, {x, cy - h / 2, 3, h}), 1.5 * ui.s, th.accent)
	}
	label(ui, &ui.f.title, 40, cy, "voz", th.text)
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
page_main :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32, cap_anchor, play_anchor: Rect) -> bool {
	th := &ui.th
	pr := m.params
	changed := false
	y: f32 = HEADER

	card(ui, {RX, y, RW, 92})
	label(ui, &ui.f.body, RX + 16, cap_anchor.y + 16, "Microphone", th.text)
	label(ui, &ui.f.body, RX + 16, play_anchor.y + 16, "Output", th.text)
	if dropdown(ui, u32(Ctl.Capture), cap_anchor, m.capture[m.capture_sel]) { p.popup = .Capture; p.scroll = max(m.capture_sel - 3, 0) }
	if dropdown(ui, u32(Ctl.Playback), play_anchor, m.playback[m.playback_sel]) { p.popup = .Playback; p.scroll = max(m.playback_sel - 3, 0) }
	y += 92 + 8

	// Noise suppression: toggle + strength on one row.
	card(ui, {RX, y, RW, 48})
	if toggle(ui, u32(Ctl.NS_On), RX + 16, y + 24, "Noise suppression", &pr.ns_on) {
		changed = true
		if pr.ns_on do p.ns_suspended = false // re-enabling clears the overload notice
	}
	ns_cy, ns_x := y + 24, RX + 206
	changed |= slider(ui, u32(Ctl.NS_Strength), {ns_x, ns_cy - 12, RX + RW - 76 - ns_x, 24}, &pr.ns_strength, 0, 1, 0.05, pr.ns_on)
	pct_num: [16]u8
	pct: [20]u8
	pn := copy(pct[:], num_text(pct_num[:], pr.ns_strength * 100, 0))
	pn += copy(pct[pn:], "%")
	label(ui, &ui.f.body, RX + RW - 16, ns_cy, string(pct[:pn]), pr.ns_on ? th.sub : th.disabled, .Right)
	y += 48 + 8

	card(ui, {RX, y, RW, 48})
	changed |= toggle(ui, u32(Ctl.Gate_On), RX + 16, y + 24, "Gate", &pr.gate_on)
	changed |= toggle(ui, u32(Ctl.Comp_On), RX + 128, y + 24, "Compressor", &pr.comp_on)
	changed |= toggle(ui, u32(Ctl.Bypass), RX + 286, y + 24, "Bypass", &pr.bypass)
	y += 48 + 8

	card(ui, {RX, y, RW, 164})
	changed |= slider_row(ui, .Input_Gain, RX, RW, y + 24, "Input gain", &pr.input_gain_db, -24, 24, 0.5, " dB")
	changed |= slider_row(ui, .Ratio, RX, RW, y + 62, "Ratio", &pr.comp_ratio, 1, 10, 0.1, " : 1", pr.comp_on)
	changed |= slider_row(ui, .Makeup, RX, RW, y + 100, "Makeup", &pr.comp_makeup_db, 0, 24, 0.5, " dB", pr.comp_on)
	changed |= slider_row(ui, .Output_Gain, RX, RW, y + 138, "Output gain", &pr.output_gain_db, -24, 24, 0.5, " dB")
	y += 164 + 8

	NW := (RW - 16) / 3
	if nav_card(ui, u32(Ctl.Advanced), {RX, y, NW, 48}, "Advanced", "") do p.page = .Advanced
	if nav_card(ui, u32(Ctl.Monitor_Nav), {RX + NW + 8, y, NW, 48}, "Monitor", "") do p.page = .Monitor
	if nav_card(ui, u32(Ctl.Shortcuts_Nav), {RX + 2 * (NW + 8), y, NW, 48}, "Shortcuts", "") do p.page = .Shortcuts
	return changed
}

@(private)
page_advanced :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32) -> bool {
	th := &ui.th
	pr := m.params
	changed := false
	if back_header(ui, u32(Ctl.Back), RX, HEADER + 16, "Advanced") do p.page = .Main

	ROW     :: 30
	GRAPH_H :: 110
	y: f32 = HEADER + 40
	card(ui, {RX, y, RW, 44 + GRAPH_H + 38})
	cy := y + 24
	changed |= toggle(ui, u32(Ctl.Highpass_On), RX + 16, cy, "High-pass", &pr.highpass_on)
	hp_x := RX + 150
	changed |= slider(ui, u32(Ctl.Highpass_Hz), {hp_x, cy - 12, RX + RW - 76 - hp_x, 24}, &pr.highpass_hz, 20, 300, 5, pr.highpass_on)
	hz_num: [16]u8
	hz: [24]u8
	hn := copy(hz[:], num_text(hz_num[:], pr.highpass_hz, 0))
	hn += copy(hz[hn:], " Hz")
	label(ui, &ui.f.body, RX + RW - 16, cy, string(hz[:hn]), pr.highpass_on ? th.sub : th.disabled, .Right)

	graph := Rect{RX + 12, y + 44, RW - 24, GRAPH_H}
	if pr.eq[p.eq_sel].kind == .Off do for b, i in pr.eq do if b.kind != .Off { p.eq_sel = i; break }
	changed |= eq_graph(ui, graph, pr, &p.eq_sel)
	ry := graph.y + graph.h + 19
	eq_readout(ui, RX + 16, ry, pr.eq[p.eq_sel], p.eq_sel)
	label(ui, &ui.f.caption, RX + RW - 16, ry, "drag  ·  scroll for width", th.faint, .Right)
	y += 44 + GRAPH_H + 38 + 8

	card(ui, {RX, y, RW, 6 * ROW + 12})
	cy = y + 6 + ROW / 2
	if toggle(ui, u32(Ctl.Gate_Voice), RX + 16, cy, "Voice-activated gate", &pr.gate_voice) {
		changed = true
		if pr.gate_voice do p.ns_suspended = false
	}
	cy += ROW
	changed |= slider_row(ui, .Voice_Thresh, RX, RW, cy, "Confidence", &pr.gate_voice_thresh, 0.05, 0.95, 0.05, "%", pr.gate_on && pr.gate_voice, 100); cy += ROW
	changed |= slider_row(ui, .Gate_Release, RX, RW, cy, "Gate release", &pr.gate_release_ms, 10, 1000, 10, " ms", pr.gate_on); cy += ROW
	changed |= slider_row(ui, .Comp_Attack, RX, RW, cy, "Comp attack", &pr.comp_attack_ms, 0.5, 100, 0.5, " ms", pr.comp_on); cy += ROW
	changed |= slider_row(ui, .Comp_Release, RX, RW, cy, "Comp release", &pr.comp_release_ms, 10, 1000, 10, " ms", pr.comp_on); cy += ROW
	changed |= toggle(ui, u32(Ctl.Limiter_On), RX + 16, cy, "Limiter", &pr.limiter_on)
	changed |= slider(ui, u32(Ctl.Limiter_Ceiling), {RX + 112, cy - 12, RW - 112 - 76, 24}, &pr.limiter_ceiling_db, -12, 0, 0.5, pr.limiter_on)
	ceil_num: [16]u8
	ceil_txt: [24]u8
	cn := copy(ceil_txt[:], num_text(ceil_num[:], pr.limiter_ceiling_db, 1))
	cn += copy(ceil_txt[cn:], " dB")
	label(ui, &ui.f.body, RX + RW - 16, cy, string(ceil_txt[:cn]), pr.limiter_on ? th.sub : th.disabled, .Right)
	return changed
}

// Label | slider | value, one row centered on cy.
@(private)
slider_row :: proc(ui: ^Ui, id: Ctl, RX, RW, cy: f32, name: string, v: ^f32, lo, hi, step: f32, unit: string, enabled := true, display_mul: f32 = 1) -> bool {
	th := &ui.th
	label(ui, &ui.f.body, RX + 16, cy, name, enabled ? th.text : th.disabled, .Left, 92)
	changed := slider(ui, u32(id), {RX + 112, cy - 12, RW - 112 - 76, 24}, v, lo, hi, step, enabled)
	num: [32]u8
	txt: [40]u8
	n := copy(txt[:], num_text(num[:], v^ * display_mul, step * display_mul < 1 ? 1 : 0))
	n += copy(txt[n:], unit)
	label(ui, &ui.f.body, RX + RW - 16, cy, string(txt[:n]), enabled ? th.sub : th.disabled, .Right)
	return changed
}

@(private)
meter :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model) -> (changed: bool) {
	th := &ui.th
	pr := m.params
	if m.stats_new do meter_advance(p, m.stats, m.dt)
	if panel_out_muted(m) do p.out_db = METER_DB_MIN // drop now instead of falling for seconds

	cr := meter_card()
	card(ui, cr)
	label(ui, &ui.f.strong, cr.x + 14, cr.y + 18, "Level", th.text)

	// Voice indicator: RNNoise thinks you're talking. Hidden when RNNoise isn't running.
	if p.vad >= 0 {
		talking := p.vad >= pr.gate_voice_thresh
		rx := cr.x + cr.w - 14
		label(ui, &ui.f.small_strong, rx, cr.y + 18, "VOICE", talking ? th.green : th.faint, .Right)
		tw := text_width(ui.gc, &ui.f.small_strong, "VOICE") / ui.s
		dx, dy := (rx - tw - 8) * ui.s, (cr.y + 18) * ui.s
		if talking do fill_circle(ui.c, dx, dy, 6 * ui.s, with_alpha(th.green, 0.25))
		fill_circle(ui.c, dx, dy, 3.5 * ui.s, talking ? th.green : th.disabled)
	}

	top, bot := cr.y + 40, cr.y + cr.h - 30
	ydb :: proc(top, bot, db: f32) -> f32 { return top + (bot - top) * clamp(db / METER_DB_MIN, 0, 1) }
	IN_X :: f32(16 + 38); BAR_W :: f32(18)
	GR_X :: IN_X + BAR_W + 8;  GR_W :: f32(6)
	OUT_X :: GR_X + GR_W + 8
	PILL_X :: OUT_X + BAR_W + 6

	for db := f32(0); db >= METER_DB_MIN; db -= 10 {
		num: [8]u8
		y := ydb(top, bot, db)
		label(ui, &ui.f.small, IN_X - 10, y, num_text(num[:], db, 0), th.faint, .Right)
		fill_rect(ui.c, S(ui, {IN_X - 6, y - 0.5, 3, 1}), th.disabled)
	}

	gate_db := pr.gate_on ? pr.gate_thresh_db : METER_DB_MIN
	seg_bar(ui, IN_X, BAR_W, top, bot, p.in_db, p.peak_db, gate_db, pr.comp_on ? pr.comp_thresh_db : CLIP_WARN_DB, th.green, th.red)
	seg_bar(ui, OUT_X, BAR_W, top, bot, p.out_db, METER_DB_MIN, METER_DB_MIN, CLIP_WARN_DB, th.accent, th.red)

	fill_rrect(ui.c, S(ui, {GR_X, top - 2, GR_W, bot - top + 4}), 3 * ui.s, th.meter_bg)
	grh := (bot - top) * clamp(p.gr_db / -METER_DB_MIN, 0, 1)
	if grh > 0.5 do fill_rrect(ui.c, S(ui, {GR_X + 1, top, GR_W - 2, grh}), 2 * ui.s, th.red)

	// Threshold lines. Gate first so the compressor line wins when they overlap.
	changed |= threshold(ui, .Gate_Line, &pr.gate_thresh_db, top, bot, IN_X, PILL_X, th.amber, "G", pr.gate_on)
	changed |= threshold(ui, .Comp_Line, &pr.comp_thresh_db, top, bot, IN_X, PILL_X, th.red, "C", pr.comp_on)

	lg := cr.y + cr.h - 15
	label(ui, &ui.f.small_strong, IN_X + BAR_W / 2, lg, "IN", th.sub, .Center)
	label(ui, &ui.f.small, GR_X + GR_W / 2, lg, "GR", th.faint, .Center)
	label(ui, &ui.f.small_strong, OUT_X + BAR_W / 2, lg, "OUT", panel_out_muted(m) ? th.red : th.sub, .Center)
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
	unlit := mix(th.meter_bg, th.text, th.dark ? 0.06 : 0.08)
	show_peak := peak_db > METER_DB_MIN + 0.5

	for y1 := math.round(pbot); y1 - pitch + gap >= ptop - 0.5; y1 -= pitch {
		y0 := y1 - pitch + gap
		center_db := METER_DB_MIN * ((y0 + y1) * 0.5 - ptop) / (pbot - ptop)
		col := unlit
		if center_db <= level_db do col = center_db >= hot_db ? hot : base
		if show_peak && center_db <= peak_db && center_db > peak_db - seg_db do col = th.text
		if center_db < dim_db do col = mix(th.meter_bg, col, col == unlit ? 0.5 : 0.4)
		fill_rect(ui.c, {x0, y0, x1 - x0, y1 - y0}, col)
	}
}

@(private)
threshold :: proc(ui: ^Ui, id: Ctl, db: ^f32, top, bot, bx, px: f32, col: Color, tag: string, on: bool) -> bool {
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

	c := on ? col : with_alpha(col, 0.4)
	thick: f32 = it.hover || it.held ? 2 : 1.5
	fill_rect(ui.c, S(ui, {bx - 4, y - thick / 2, px - bx + 4, thick}), c)
	pill := Rect{px, y - PH / 2, PW, PH}
	if it.hover || it.held do fill_shadow(ui.c, S(ui, {pill.x, pill.y + 2, pill.w, pill.h}), PH / 2 * ui.s, 6 * ui.s, ui.th.shadow)
	fill_rrect(ui.c, S(ui, pill), PH / 2 * ui.s, c)
	ink := ui.th.dark ? rgb(16, 16, 20) : rgb(255, 255, 255)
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
