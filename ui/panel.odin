package ui

import "core:math"
import "core:strconv"
import "core:strings"

import "../config"
import "../dsp"

// The voz window contents. Portable: the platform layer feeds input + a model and presents
// the canvas. Main page = meter + essentials; Advanced page replaces the right column.

VOZ_VERSION :: "0.1.0"

PANEL_W :: 640
PANEL_H :: 574

METER_DB_MIN :: f32(-60)
CLIP_WARN_DB :: f32(-3)
HEADER       :: 44

Page :: enum u8 { Main, EQ, Advanced, Shortcuts }
Popup :: enum u8 { None, Capture, Playback, Monitor }
Status_Kind :: enum u8 { Ok, Warn, Error }

// A meter handle and its main-page row, linked on hover.
Link :: enum u8 { None, Gate, Comp }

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
	EQ_Nav,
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
	out_peak_db, out_hold: f32,
	vad:          f32,  // < 0: RNNoise not running
	ns_suspended: bool, // overload guard tripped (shown until the user re-enables)
	eq_sel:       int,  // EQ band the Advanced page reads out
	// Shortcuts page: waiting for a key combination for capture_action. The host suspends the
	// global shortcuts meanwhile and feeds keys through Ui.key / Ui.mods.
	capturing:      bool,
	capture_action: config.Hotkey_Action,
	capture_refused: bool, // the last key needs a modifier
	link: Link, // this frame's hovered handle or row
}

Panel_Model :: struct {
	params:       ^dsp.Params,
	capture:      []string, // [0] = "Default"
	playback:     []string, // [0] = "Auto (VB-Cable)"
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
	open_config:        bool, // show the config file
	autostart_flip:     bool,
}

panel_init :: proc "contextless" (p: ^Panel) {
	p.in_db, p.out_db, p.peak_db, p.out_peak_db = METER_DB_MIN, METER_DB_MIN, METER_DB_MIN, METER_DB_MIN
	p.vad = -1
}

// Physical rect of the meter: the only region redrawn on meter ticks.
panel_meter_clip :: proc "contextless" (ui: ^Ui) -> Clip {
	r := S(ui, meter_card())
	return {i32(r.x) - 2, i32(r.y) - 2, i32(r.x + r.w) + 3, i32(r.y + r.h) + 3}
}

// Both columns end at CONTENT_BOTTOM; the status row runs the full width under them.
@(private) CONTENT_BOTTOM :: PANEL_H - 48
@(private) STATUS_Y       :: PANEL_H - 24

@(private) meter_card :: #force_inline proc "contextless" () -> Rect { return {16, HEADER, 160, CONTENT_BOTTOM - HEADER} }

// Double-click resets a slider or handle: these say what to reset it to.
@(private) reset_live: ^dsp.Params
@(private) reset_defaults: dsp.Params
@(private) reset_monitor: ^f32

@(private)
param_default :: proc "contextless" (v: ^f32) -> (def: f32, ok: bool) {
	if v == reset_monitor do return dsp.MONITOR_DB_DEFAULT, true
	if reset_live == nil do return
	base, at := uintptr(reset_live), uintptr(v)
	if at < base || at + size_of(f32) > base + size_of(dsp.Params) do return
	return (^f32)(uintptr(&reset_defaults) + (at - base))^, true
}

panel_frame :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model) -> (res: Panel_Result) {
	res.capture, res.playback, res.monitor_dev = -1, -1, -1
	ui_begin(ui)
	th := &ui.th
	fill_rect(ui.c, S(ui, {0, 0, PANEL_W, PANEL_H}), th.bg)

	if reset_live == nil do reset_defaults = dsp.params_default()
	reset_live, reset_monitor = m.params, m.monitor.volume_db

	ui.blocked = p.popup != .None
	bypass: bool
	res.minimize, res.close, bypass, res.mute = title_bar(ui, m)
	if bypass { m.params.bypass = !m.params.bypass; res.params = true }
	// Rows are drawn after the meter, so their hover is worked out first.
	p.link = .None
	if p.page == .Main && p.popup == .None {
		RX0 :: 16 + 160 + 12
		if rect_contains({RX0, main_row_cy(2) - 20, PANEL_W - RX0 - 16, 40}, ui.mx, ui.my) do p.link = .Gate
		if rect_contains({RX0, main_row_cy(3) - 20, PANEL_W - RX0 - 16, 40}, ui.mx, ui.my) do p.link = .Comp
	}
	if meter(ui, p, m) do res.params = true

	RX :: 16 + 160 + 12
	RW :: PANEL_W - RX - 16
	cap_anchor  := Rect{RX + ROW_SLIDER_X, HEADER + 36, RW - ROW_SLIDER_X - 16, 32} // the same column as the sliders below
	play_anchor := Rect{RX + ROW_SLIDER_X, HEADER + 76, RW - ROW_SLIDER_X - 16, 32}

	switch p.page {
	case .Main:
		c, mon := page_main(ui, p, m, RX, RW, cap_anchor, play_anchor)
		res.params |= c
		res.monitor |= mon
	case .EQ:
		res.params |= page_eq(ui, p, m, RX, RW)
	case .Advanced:
		res.params |= page_advanced(ui, p, m, RX, RW)
	case .Shortcuts:
		page_shortcuts(ui, p, m, RX, RW, &res)
	}
	if p.page != .Shortcuts do p.capturing = false

	// Status line. An overload suspension outranks "Running", then mute.
	sy: f32 = STATUS_Y
	status, kind := m.status, m.status_kind
	// What the other side hears comes first: nothing, or the unprocessed mic.
	ptt_buf: [96]u8
	if kind == .Ok && m.muted {
		status, kind = "Muted: calls hear silence", .Error
	} else if kind == .Ok && panel_out_muted(m) {
		// Waiting for the key is normal, so it isn't shown as a fault.
		key_buf: [64]u8
		n := copy(ptt_buf[:], "Push to talk: hold ")
		n += copy(ptt_buf[n:], hotkey_text(m.hotkeys[.Push_To_Talk], key_buf[:]))
		status = string(ptt_buf[:n])
	} else if m.params.bypass && kind == .Ok {
		status, kind = "Bypassed: sending your mic unprocessed", .Warn
	} else if p.ns_suspended && kind == .Ok {
		status, kind = "Noise suppression paused: CPU overloaded", .Warn
	} else if len(m.notice) > 0 && kind == .Ok {
		status, kind = m.notice, .Warn
	}
	ink := kind == .Ok ? th.sub : (kind == .Warn ? th.amber : th.red) // quiet when all is well, so the alerts stand out
	{
		// The pages as tabs in the title bar, after the name, where navigation is looked for.
		x := TABS_X + 12
		pages := [?]Page{.Main, .EQ, .Advanced, .Shortcuts}
		names := [?]string{"Main", "EQ", "Advanced", "Settings"}
		ids := [?]Ctl{.Back, .EQ_Nav, .Advanced, .Shortcuts_Nav}
		for pg, i in pages {
			nav_link(ui, u32(ids[i]), x, HEADER * 0.5, names[i], &p.page, pg)
			x += nav_width(ui, names[i]) + 2
		}
		tabs_end = x - 12
	}
	label(ui, &ui.f.body, 16, sy, status, ink, .Left, PANEL_W - 32) // the footer is status alone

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

// The meter columns, left to right: threshold handles, IN, the dB scale shared by IN and OUT,
// OUT, then GR with its own numbers. Each handle sits against the meter it acts on.
@(private) PILL_X :: f32(16)
@(private) PILL_W :: f32(68)
@(private) IN_X :: PILL_X + PILL_W + 5
@(private) BAR_W :: f32(18)
@(private) SCALE_CX :: IN_X + BAR_W + 12
@(private) OUT_X :: IN_X + BAR_W + 24
@(private) GR_X :: OUT_X + BAR_W + 12
@(private) GR_W :: f32(6)

// Where the tabs start and end in the title bar; the rest of the bar drags the window.
TABS_X :: f32(84)
@(private) tabs_end: f32 = TABS_X

panel_caption_hit :: proc "contextless" (x, y: f32) -> bool {
	return y >= 0 && y < HEADER && x < title_button_rect(.Bypass).x && !(x >= TABS_X && x < tabs_end)
}

@(private) Title_Button :: enum u8 { Bypass, Mute }

// Bypass and Mute, left of the caption buttons.
@(private)
title_button_rect :: proc "contextless" (b: Title_Button) -> Rect {
	W :: 78
	x := caption_rect(.Minimize).x - 12 - W // grouped with the window buttons, apart from the tabs
	if b == .Bypass do x -= W + 8
	return {x, 8, W, HEADER - 16}
}

@(private)
title_button :: proc(ui: ^Ui, id: u32, r: Rect, text: string, on: bool, on_col: Color) -> bool {
	th := &ui.th
	it := interact(ui, id, r)
	ink := th.text
	switch {
	case on:
		fill_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, it.hover ? mix(on_col, th.bg, 0.12) : on_col)
		ink = on_col == th.text ? th.on_accent : (on_col == th.amber && th.dark ? rgb(24, 20, 12) : rgb(255, 255, 255)) // dark on amber, white on red
	case it.hover:
		fill_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, th.dark ? mix(th.bg, th.text, 0.10) : mix(th.card, th.text, 0.04))
		stroke_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, max(1, ui.s), mix(th.bg, th.text, 0.18))
	case:
		if !th.dark do fill_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, th.card) // white, so it isn't the grey of the current tab
		stroke_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, max(1, ui.s), mix(th.bg, th.text, 0.18)) // off: an outline, so a fill means on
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
	// On, they name the state they are in.
	bypass = title_button(ui, u32(Ctl.Bypass), title_button_rect(.Bypass), m.params.bypass ? "Bypassed" : "Bypass", m.params.bypass, th.amber)
	mute = title_button(ui, u32(Ctl.Mute), title_button_rect(.Mute), m.muted ? "Muted" : "Mute", m.muted, th.dark ? rgb(200, 40, 40) : th.red) // deep enough for white text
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

@(private) CHAIN_Y :: HEADER + 202

// Centre line of the nth chain row on Main.
@(private)
main_row_cy :: #force_inline proc "contextless" (n: int) -> f32 { return CHAIN_Y + 54 + 40 * f32(n) }

@(private)
page_main :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32, cap_anchor, play_anchor: Rect) -> (changed, mon: bool) {
	th := &ui.th
	pr := m.params
	mm := &m.monitor

	// Where the sound comes from and goes, then the chain in signal order.
	card(ui, {RX, HEADER, RW, 194})
	card(ui, {RX, CHAIN_Y, RW, CONTENT_BOTTOM - CHAIN_Y})
	label(ui, &ui.f.strong, RX + 16, HEADER + 20, "Devices", th.text)
	label(ui, &ui.f.strong, RX + 16, CHAIN_Y + 20, "Processing", th.text)
	mon_anchor := monitor_anchor(RX, RW)
	label(ui, &ui.f.body, RX + 16, cap_anchor.y + 16, "Microphone", th.text)
	label(ui, &ui.f.body, RX + 16, play_anchor.y + 16, "Output", th.text)
	label(ui, &ui.f.body, RX + 16, mon_anchor.y + 16, "Monitor", th.text)
	for y in ([?]f32{152}) do fill_rect(ui.c, S(ui, {RX + 16, HEADER + y, RW - 32, 1}), th.card_line)
	if dropdown(ui, u32(Ctl.Capture), cap_anchor, device_short(m.capture[m.capture_sel])) { p.popup = .Capture; p.scroll = max(m.capture_sel - 3, 0) }
	if dropdown(ui, u32(Ctl.Playback), play_anchor, device_short(m.playback[m.playback_sel])) { p.popup = .Playback; p.scroll = max(m.playback_sel - 3, 0) }
	if dropdown(ui, monitor_id(.Device), mon_anchor, device_short(mm.devices[mm.sel])) { p.popup = .Monitor; p.scroll = max(mm.sel - 3, 0) }
	if mm.on^ && mm.status_kind != .Ok && len(mm.status) > 0 {
		stroke_rrect(ui.c, S(ui, mon_anchor), CTRL_RADIUS * ui.s, max(1, ui.s), mm.status_kind == .Warn ? th.amber : th.red) // the cause of the warning below
	}
	cy := mon_anchor.y + 16 + 40
	refused := mm.on^ && mm.status_kind != .Ok && len(mm.status) > 0
	mon |= switch_row(ui, Ctl(monitor_id(.On)), RX, RW, cy, "Hear yourself", mm.on, !refused) // still on, dimmed: voz paused it, you didn't
	if refused {
		// Why you hear nothing: the reason on the heading row, "Paused" where the level would be.
		warn := mm.status_kind == .Warn ? th.amber : th.red
		label(ui, &ui.f.caption, RX + RW - 16, HEADER + 20, mm.status, warn, .Right, RW - 120)
	} else if m.playback_sel > 0 && !strings.contains(m.playback[m.playback_sel], "CABLE") {
		// Sending to a speaker defeats the point: calls get nothing from voz.
		stroke_rrect(ui.c, S(ui, play_anchor), CTRL_RADIUS * ui.s, max(1, ui.s), th.amber)
		label(ui, &ui.f.caption, RX + RW - 16, HEADER + 20, "Output is not a cable, so calls won't hear voz", th.amber, .Right, RW - 120)
	}
	mon |= row_slider(ui, Ctl(monitor_id(.Volume)), RX, RW, cy, mm.volume_db, dsp.MONITOR_DB_MIN, dsp.MONITOR_DB_MAX, 0.5, " dB", mm.on^ && !refused, note = refused ? "Paused" : "")

	// Bypass skips the chain but the rows stay editable, so they keep their contrast; the card says it.
	ROW :: 40
	if pr.bypass do label(ui, &ui.f.caption, RX + RW - 16, CHAIN_Y + 20, "Not applied while bypassed", th.amber, .Right)
	ui.quiet = pr.bypass // controls stay live but the whole row reads as skipped
	defer ui.quiet = false
	for i in 1 ..< 6 do fill_rect(ui.c, S(ui, {RX + 16, main_row_cy(i) - ROW / 2, RW - 32, 1}), th.card_line)
	live := true
	cy = main_row_cy(0)
	// The row linked to a hovered meter handle gets a quiet fill.
	if p.link != .None {
		lcy := main_row_cy(p.link == .Gate ? 2 : 3)
		fill_rrect(ui.c, S(ui, {RX + 10, lcy - ROW / 2 + 3, RW - 20, ROW - 6}), CTRL_RADIUS * ui.s, mix(th.card, th.ctrl_hover, 0.6))
	}
	changed |= slider_row(ui, .Input_Gain, RX, RW, cy, "Input gain", &pr.input_gain_db, -24, 24, 0.5, " dB", live); cy += ROW
	if switch_row(ui, .NS_On, RX, RW, cy, "Noise suppression", &pr.ns_on, live) {
		changed = true
		if pr.ns_on do p.ns_suspended = false // re-enabling clears the overload notice
	}
	changed |= row_slider(ui, .NS_Strength, RX, RW, cy, &pr.ns_strength, 0, 1, 0.05, "%", live && pr.ns_on, 100); cy += ROW
	changed |= switch_row(ui, .Gate_On, RX, RW, cy, "Gate", &pr.gate_on, live)
	changed |= row_slider(ui, .Gate_Thresh, RX, RW, cy, &pr.gate_thresh_db, METER_DB_MIN, 0, 1, " dB", live && pr.gate_on); cy += ROW
	changed |= switch_row(ui, .Comp_On, RX, RW, cy, "Compressor", &pr.comp_on, live)
	changed |= row_slider(ui, .Comp_Thresh, RX, RW, cy, &pr.comp_thresh_db, METER_DB_MIN, 0, 1, " dB", live && pr.comp_on); cy += ROW
	changed |= slider_row(ui, .Output_Gain, RX, RW, cy, "Output gain", &pr.output_gain_db, -24, 24, 0.5, " dB", live); cy += ROW
	changed |= switch_row(ui, .Limiter_On, RX, RW, cy, "Limiter", &pr.limiter_on, live)
	changed |= row_slider(ui, .Limiter_Ceiling, RX, RW, cy, &pr.limiter_ceiling_db, -12, 0, 0.5, " dB", live && pr.limiter_on)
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

// A tab: quiet text that opens a page; x is its left edge plus 12.
@(private)
nav_link :: proc(ui: ^Ui, id: u32, x, cy: f32, text: string, page: ^Page, to: Page) {
	th := &ui.th
	w := nav_width(ui, text)
	r := Rect{x - 12, cy - 14, w, 28}
	it := interact(ui, id, r)
	here := page^ == to
	if here {
		// The current tab: a surface like the cards, with an edge so it shows in light too.
		fill_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, th.dark ? th.ctrl : mix(th.bg, th.text, 0.10))
		stroke_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, max(1, ui.s), mix(th.bg, th.text, th.dark ? 0.14 : 0.12))
	} else if it.hover {
		fill_rrect(ui.c, S(ui, r), CTRL_RADIUS * ui.s, it.held ? th.ctrl_press : th.ctrl_hover)
	}
	label(ui, &ui.f.body, x, cy, text, it.hover || here ? th.text : th.sub)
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
	label(ui, &ui.f.body, RX + 16, cy, name, !enabled ? ui.th.disabled : (ui.quiet ? ui.th.sub : ui.th.text), .Left, ROW_SLIDER_X - 24)
}

// Name plus a switch at the right edge.
@(private)
switch_row :: proc(ui: ^Ui, id: Ctl, RX, RW, cy: f32, name: string, v: ^bool, live := true) -> bool {
	row_label(ui, RX, cy, name, live)
	return toggle(ui, u32(id), RX + RW - 16 - 32, cy, v, !live)
}

@(private)
row_slider :: proc(ui: ^Ui, id: Ctl, RX, RW, cy: f32, v: ^f32, lo, hi, step: f32, unit: string, enabled := true, display_mul: f32 = 1, note := "") -> bool {
	th := &ui.th
	x0 := RX + ROW_SLIDER_X
	changed := slider(ui, u32(id), {x0, cy - 12, RX + RW - ROW_SLIDER_R - x0, 24}, v, lo, hi, step, enabled)
	// Double-click puts it back to the default.
	if enabled && ui.double && rect_contains({x0, cy - 12, RX + RW - ROW_SLIDER_R - x0, 24}, ui.mx, ui.my) {
		if def, ok := param_default(v); ok && def != v^ { v^ = def; changed = true }
		ui.active = 0 // don't let the held press drag it away again
	}
	num: [32]u8
	txt: [40]u8
	n := copy(txt[:], num_text(num[:], v^ * display_mul, step * display_mul < 1 ? 1 : 0))
	n += copy(txt[n:], unit)
	if len(note) > 0 {
		label(ui, &ui.f.body, RX + RW - ROW_VALUE_R, cy, note, th.amber, .Right) // in place of the value
	} else {
		label(ui, &ui.f.body, RX + RW - ROW_VALUE_R, cy, string(txt[:n]), enabled && !ui.quiet ? th.sub : th.disabled, .Right)
	}
	return changed
}

// The EQ on its own page, so the graph has room: high-pass, the selected band, the graph.
@(private)
page_eq :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32) -> bool {
	th := &ui.th
	pr := m.params
	changed := false
	y: f32 = HEADER
	card(ui, {RX, y, RW, CONTENT_BOTTOM - y})
	cy := y + 26
	changed |= switch_row(ui, .Highpass_On, RX, RW, cy, "High-pass", &pr.highpass_on)
	changed |= row_slider(ui, .Highpass_Hz, RX, RW, cy, &pr.highpass_hz, 20, 300, 5, " Hz", pr.highpass_on)
	fill_rect(ui.c, S(ui, {RX + 16, cy + 20, RW - 32, 1}), th.card_line)
	cy += 40
	if pr.eq[p.eq_sel].kind == .Off do for b, i in pr.eq do if b.kind != .Off { p.eq_sel = i; break }
	eq_readout(ui, RX + 16, cy, pr.eq[p.eq_sel], p.eq_sel)
	graph := Rect{RX + 16, cy + 20, RW - 32, CONTENT_BOTTOM - 36 - (cy + 20)}
	changed |= eq_graph(ui, graph, pr, &p.eq_sel)
	label(ui, &ui.f.caption, RX + 16, CONTENT_BOTTOM - 18, "Drag a point to move it, scroll to change Q, double-click to reset", th.sub, .Left, RW - 32)
	return changed
}

@(private)
page_advanced :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32) -> bool {
	th := &ui.th
	pr := m.params
	changed := false
	
	// Gate detail, then compressor detail, each its own card. Every row says what it does in a
	// line under it, since there are no tooltips.
	HEAD :: 34
	ROW := f32(CONTENT_BOTTOM - HEADER - 2 * (HEAD + 6) - 8) / 7 // seven rows share the page, so neither card has a blank end
	line :: proc(ui: ^Ui, RX, RW, y: f32) { fill_rect(ui.c, S(ui, {RX + 16, y, RW - 32, 1}), ui.th.card_line) }
	about :: proc(ui: ^Ui, RX, RW, cy: f32, text: string, on: bool) {
		label(ui, &ui.f.caption, RX + 16, cy + 13, text, on ? ui.th.sub : ui.th.disabled, .Left, RW - 32)
	}
	slider_about :: proc(ui: ^Ui, id: Ctl, RX, RW, cy: f32, name, text: string, v: ^f32, lo, hi, step: f32, unit: string, on: bool, mul: f32 = 1) -> bool {
		c := slider_row(ui, id, RX, RW, cy - 8, name, v, lo, hi, step, unit, on, mul)
		about(ui, RX, RW, cy, text, on)
		return c
	}
	y: f32 = HEADER
	gate_h: f32 = HEAD + 3 * ROW + 6
	card(ui, {RX, y, RW, gate_h})
	label(ui, &ui.f.strong, RX + 16, y + 20, "Gate", pr.gate_on ? th.text : th.faint)
	cy := y + HEAD + ROW / 2
	if switch_row(ui, .Gate_Voice, RX, RW, cy - 8, "Voice detection", &pr.gate_voice, pr.gate_on) {
		changed = true
		if pr.gate_voice do p.ns_suspended = false
	}
	about(ui, RX, RW, cy, "Opens only for speech, not keys or fans", pr.gate_on)
	line(ui, RX, RW, cy + ROW / 2); cy += ROW
	changed |= slider_about(ui, .Voice_Thresh, RX, RW, cy, "Strictness", "How sure it must be that you're talking", &pr.gate_voice_thresh, 0.05, 0.95, 0.05, "%", pr.gate_on && pr.gate_voice, 100)
	line(ui, RX, RW, cy + ROW / 2); cy += ROW
	changed |= slider_about(ui, .Gate_Release, RX, RW, cy, "Release", "How long it stays open after you stop", &pr.gate_release_ms, 10, 1000, 10, " ms", pr.gate_on)

	comp_y := y + gate_h + 8
	card(ui, {RX, comp_y, RW, CONTENT_BOTTOM - comp_y}) // to the bottom, like every tab
	label(ui, &ui.f.strong, RX + 16, comp_y + 20, "Compressor", pr.comp_on ? th.text : th.faint)
	cy = comp_y + HEAD + ROW / 2
	changed |= slider_about(ui, .Ratio, RX, RW, cy, "Ratio", "How hard loud parts are pulled down", &pr.comp_ratio, 1, 10, 0.1, ":1", pr.comp_on)
	line(ui, RX, RW, cy + ROW / 2); cy += ROW
	changed |= slider_about(ui, .Makeup, RX, RW, cy, "Makeup gain", "Brings the level back up after compression", &pr.comp_makeup_db, 0, 24, 0.5, " dB", pr.comp_on)
	line(ui, RX, RW, cy + ROW / 2); cy += ROW
	changed |= slider_about(ui, .Comp_Attack, RX, RW, cy, "Attack", "How fast it reacts to a loud sound", &pr.comp_attack_ms, 0.5, 100, 0.5, " ms", pr.comp_on)
	line(ui, RX, RW, cy + ROW / 2); cy += ROW
	changed |= slider_about(ui, .Comp_Release, RX, RW, cy, "Release", "How fast it lets go once it's quiet", &pr.comp_release_ms, 10, 1000, 10, " ms", pr.comp_on)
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
	if panel_out_muted(m) do p.out_db, p.out_peak_db = METER_DB_MIN, METER_DB_MIN // drop now instead of falling for seconds

	// No card: the meter sits on the window, so the controls are the only surfaces.
	cr := meter_card()
	top, bot := cr.y + 22, cr.y + cr.h - 20

	// Peak readouts over each bar: red once a peak reaches 0 dB.
	peak_label :: proc(ui: ^Ui, cx, y, db: f32) {
		num: [8]u8
		text := db <= METER_DB_MIN + 0.5 ? "−∞" : num_text(num[:], db, 0) // silence, so the row never empties
		label(ui, &ui.f.caption, cx, y, text, db >= -0.5 ? ui.th.red : ui.th.text, .Center)
	}
	ny := cr.y + 6 // caps line up with the surface top
	peak_label(ui, IN_X + BAR_W / 2, ny, p.peak_db)
	if !m.muted && panel_out_muted(m) {
		label(ui, &ui.f.caption, OUT_X + BAR_W / 2, ny, "PTT", th.sub, .Center) // why it's silent
	} else {
		peak_label(ui, OUT_X + BAR_W / 2, ny, p.out_peak_db)
	}
	gr_num: [8]u8
	gr_txt: [12]u8
	gn := copy(gr_txt[:], num_text(gr_num[:], p.gr_db, 0)) // unsigned, like its scale
	label(ui, &ui.f.caption, GR_X + GR_W / 2, ny, p.gr_db >= 0.5 ? string(gr_txt[:gn]) : "0", th.text, .Center) // gain taken away, so it reads as a cut

	// Voice indicator for the voice gate: RNNoise thinks you're talking.
	if p.vad >= 0 && pr.gate_voice && pr.gate_on {
		talking := p.vad >= pr.gate_voice_thresh
		label(ui, &ui.f.small_strong, PILL_X + PILL_W, ny, "VOICE", talking ? th.green : th.faint, .Right) // over the gate's handle
	}

	ydb :: proc(top, bot, db: f32) -> f32 { return top + (bot - top) * clamp(db / METER_DB_MIN, 0, 1) }
	for db := f32(0); db >= METER_DB_MIN; db -= 10 {
		num: [8]u8
		y := ydb(top, bot, db)
		label(ui, &ui.f.small, SCALE_CX, y, num_text(num[:], db, 0), th.sub, .Center)
	}

	// Two tones: lit above the gate threshold, dim below it (the gate holds that back).
	gate_db := pr.gate_on && !pr.bypass ? pr.gate_thresh_db : METER_DB_MIN
	lit := mix(th.meter_bg, th.text, th.dark ? 0.68 : 0.72)
	seg_bar(ui, IN_X, BAR_W, top, bot, p.in_db, p.peak_db, gate_db, lit)
	seg_bar(ui, OUT_X, BAR_W, top, bot, p.out_db, p.out_peak_db, METER_DB_MIN, lit)
	gr_bar(ui, GR_X, GR_W, top, bot, p.gr_db)

	// Threshold handles left of IN, their lines across it. Gate first so the compressor wins on overlap.
	// A handle lights with its row: hovering either one shows the other.
	changed |= threshold(ui, .Gate_Line, &pr.gate_thresh_db, top, bot, IN_X, PILL_X, "Gate", pr.gate_on && !pr.bypass, &p.link, .Gate)
	changed |= threshold(ui, .Comp_Line, &pr.comp_thresh_db, top, bot, IN_X, PILL_X, "Comp", pr.comp_on && !pr.bypass, &p.link, .Comp)

	lg := cr.y + cr.h - 6 // baseline on the surface bottom
	label(ui, &ui.f.small_strong, IN_X + BAR_W / 2, lg, "IN", th.sub, .Center)
	label(ui, &ui.f.small_strong, GR_X + GR_W / 2, lg, "GR", th.sub, .Center)
	label(ui, &ui.f.small_strong, OUT_X + BAR_W / 2, lg, "OUT", m.muted ? th.red : th.sub, .Center)
	return
}

@(private)
seg_bar :: proc(ui: ^Ui, x, w, top, bot, level_db, peak_db, dim_db: f32, lit: Color) {
	th := &ui.th
	s := ui.s
	fill_rrect(ui.c, S(ui, {x - 2, top - 2, w + 4, bot - top + 4}), 4 * s, th.meter_bg)

	pitch := max(math.round(4 * s), 3)
	gap   := max(math.round(s), 1)
	x0, x1 := math.round(x * s), math.round((x + w) * s)
	ptop, pbot := top * s, bot * s
	seg_db := -METER_DB_MIN * pitch / (pbot - ptop)
	unlit := mix(th.meter_bg, th.text, th.dark ? 0.04 : 0.10)
	show_peak := peak_db > METER_DB_MIN + 0.5

	for y1 := math.round(pbot); y1 - pitch + gap >= ptop - 0.5; y1 -= pitch {
		y0 := y1 - pitch + gap
		center_db := METER_DB_MIN * ((y0 + y1) * 0.5 - ptop) / (pbot - ptop)
		col := unlit
		if center_db <= level_db do col = center_db >= CLIP_WARN_DB ? th.red : (center_db < dim_db ? mix(th.meter_bg, lit, 0.4) : lit)
		if show_peak && center_db <= peak_db && center_db > peak_db - seg_db do col = center_db >= CLIP_WARN_DB ? th.red : th.text
		fill_rect(ui.c, {x0, y0, x1 - x0, y1 - y0}, col)
	}
}

@(private)
threshold :: proc(ui: ^Ui, id: Ctl, db: ^f32, top, bot, bx, px: f32, tag: string, on: bool, link: ^Link, mine: Link) -> bool {
	th := &ui.th
	y := top + (bot - top) * clamp(db^ / METER_DB_MIN, 0, 1)
	PW, PH :: PILL_W, f32(20)
	hit := Rect{px, y - 10, bx + BAR_W + 4 - px, 20}
	it := interact(ui, u32(id), hit)
	if it.hover || it.held do ui.cursor = .Resize_NS

	changed := false
	if it.hover && ui.double {
		if def, ok := param_default(db); ok && def != db^ { db^ = def; changed = true; y = top + (bot - top) * clamp(def / METER_DB_MIN, 0, 1) }
		ui.active = 0
	} else if it.held {
		v := clamp(math.round((ui.my - top) / (bot - top) * METER_DB_MIN * 2) / 2, METER_DB_MIN, 0)
		if v != db^ { db^ = v; changed = true; y = top + (bot - top) * (v / METER_DB_MIN) }
	} else if it.hover && ui.wheel != 0 {
		db^ = clamp(db^ + ui.wheel * 0.5, METER_DB_MIN, 0)
		changed = true
	}

	// Quiet at rest, solid while you hover or drag it, or hover its row.
	if it.hover || it.held do link^ = mine
	active := it.hover || it.held || link^ == mine
	line := on ? th.sub : th.disabled
	thick: f32 = active ? 2 : 1
	// From the handle straight across IN, the signal it acts on.
	fill_rect(ui.c, S(ui, {px + PW, y - thick / 2, bx + BAR_W + 1 - (px + PW), thick}), active ? th.text : line)
	pill := Rect{px, y - PH / 2, PW, PH}
	if active do fill_shadow(ui.c, S(ui, {pill.x, pill.y + 2, pill.w, pill.h}), PH / 2 * ui.s, 6 * ui.s, th.shadow)
	solid := active
	fill_rrect(ui.c, S(ui, pill), PH / 2 * ui.s, solid ? th.text : (th.dark ? th.ctrl_hover : th.card))
	if !solid && !th.dark do stroke_rrect(ui.c, S(ui, pill), PH / 2 * ui.s, max(1, ui.s), mix(th.bg, th.text, 0.2)) // pale on pale needs an edge
	ink := solid ? th.on_accent : (on ? th.text : th.faint)
	label(ui, &ui.f.small_strong, px + 8, y, tag, with_alpha(ink, 0.6))
	num: [16]u8
	is_whole := db^ == math.floor(db^)
	label(ui, &ui.f.small_strong, px + PW - 8, y, num_text(num[:], db^, is_whole ? 0 : 1), ink, .Right)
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
	if out_db >= p.out_peak_db {
		p.out_peak_db, p.out_hold = out_db, 1
	} else {
		p.out_hold -= dt
		if p.out_hold <= 0 do p.out_peak_db = max(p.out_peak_db - fall, METER_DB_MIN)
	}
}

// Fixed-point text without strconv's forced '+' sign.
num_text :: proc(buf: []u8, v: f32, decimals: int) -> string {
	// The same few values are formatted every frame, and strconv is slow: keep its answers.
	bits := transmute(u32)v
	m := &num_memo[((bits * 2654435761) >> 26 ~ u32(decimals)) & (NUM_MEMO - 1)]
	if m.len > 0 && m.bits == bits && m.decimals == decimals && m.buf_len == len(buf) {
		copy(buf, m.text[:m.len])
		return string(buf[:m.len])
	}
	k := math.pow(f32(10), f32(decimals))
	r := math.round(v * k) / k
	if r == 0 do r = 0 // no "-0"
	s := strconv.write_float(buf, f64(r), 'f', decimals, 32)
	if len(s) > 0 && s[0] == '+' do s = s[1:]
	// A real minus sign, not a hyphen.
	if len(s) > 0 && s[0] == '-' && len(s) + 2 <= len(buf) {
		n := copy(buf[3:], s[1:])
		copy(buf[:3], "−")
		s = string(buf[:n + 3])
	}
	if len(s) > 0 && len(s) <= len(m.text) {
		m.bits, m.decimals, m.buf_len, m.len = bits, decimals, len(buf), len(s)
		copy(m.text[:], s)
	}
	return s
}

@(private) NUM_MEMO :: 64 // power of two

// One num_text result, for exactly the value, decimals and buffer size it was made with.
@(private)
Num_Memo :: struct {
	bits:     u32,
	decimals: int,
	buf_len:  int,
	len:      int,
	text:     [24]u8,
}

// Per thread: the UI has one, and the tests run panels on several at once.
@(private, thread_local) num_memo: [NUM_MEMO]Num_Memo

@(private)
drop_negative_zero :: #force_inline proc "contextless" (v: f32) -> f32 {
	return v == 0 ? 0 : v
}

@(private) GR_DB_MAX :: f32(30) // 10, 20, 30 land on the level scale's −20, −40, −60 rows

@(private)
gr_bar :: proc(ui: ^Ui, x, w, top, bot, gr_db: f32) {
	th := &ui.th
	s := ui.s
	fill_rrect(ui.c, S(ui, {x - 1, top - 2, w + 2, bot - top + 4}), 3 * s, th.dark ? th.meter_bg : mix(th.meter_bg, th.text, 0.08)) // a visible well in light too
	pitch := max(math.round(4 * s), 3)
	gap   := max(math.round(s), 1)
	x0, x1 := math.round(x * s), math.round((x + w) * s)
	depth := top * s + (bot - top) * s * clamp(gr_db / GR_DB_MAX, 0, 1) // its own scale: a voice rarely needs more
	for y0 := math.round(top * s); y0 + pitch - gap < depth; y0 += pitch {
		fill_rect(ui.c, {x0, y0, x1 - x0, pitch - gap}, th.sub)
	}
	// Its own numbers, on the same rows as the level scale's.
	for db in ([?]f32{10, 20, 30}) {
		ty := math.round((top + (bot - top) * db / GR_DB_MAX) * s)
		num: [4]u8
		label(ui, &ui.f.small, x1 / s + 3, ty / s, num_text(num[:], db, 0), th.faint)
	}
}

// Buttons that sit on the window background: card coloured in light so they don't vanish.
@(private)
button_rest :: #force_inline proc "contextless" (th: ^Theme) -> Color { return th.dark ? th.ctrl : th.card }
