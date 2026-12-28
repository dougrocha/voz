package voz_ui

import "core:math"
import "core:strconv"
import "core:strings"

import "../config"
import "../dsp"
import vd "veil:draw"
import v "veil:ui"

// The voz window contents, built with veil. The host feeds it a model each frame and acts on the
// result. The meter stays at the left; the pages share the space beside it.

VOZ_VERSION :: "0.1.0"

PANEL_W :: 640
PANEL_H :: 574

HEADER    :: 44
@(private) FOOTER    :: 48
@(private) CONTENT_H :: PANEL_H - HEADER - FOOTER
@(private) CARD_W    :: PANEL_W - 2 * 16 - METER_W - 12

Page :: enum u8 { Main, EQ, Advanced, Settings }
Status_Kind :: enum u8 { Ok, Warn, Error }

// A meter handle and its main-page row, linked on hover.
@(private) Handle :: enum u8 { None, Gate, Comp }

Panel :: struct {
	page:   Page,
	// Meter display state (dB), smoothed in the UI so the audio side stays dumb.
	in_db, out_db, gr_db: f32,
	peak_db, peak_hold:   f32,
	out_peak_db, out_hold: f32,
	vad:          f32,  // < 0: RNNoise not running
	ns_suspended: bool, // overload guard tripped (shown until the user re-enables)
	eq_sel:       int,  // EQ band the EQ page reads out
	// Settings page: waiting for a key combination for capture_action. The host suspends the
	// global shortcuts meanwhile.
	capturing:       bool,
	capture_action:  config.Hotkey_Action,
	capture_mods:    config.Hotkey_Mods, // held so far
	capture_refused: bool, // the last key needs a modifier
}

// Hear yourself: plays what VB-Cable gets (about 20 ms late) on a second output, usually
// headphones. The host owns the device; this edits the settings.
Monitor_Model :: struct {
	on:          ^bool,
	volume_db:   ^f32,
	devices:     []string, // [0] = "Default"
	sel:         int,      // -1: the saved device is not in the list
	saved:       string,   // its name; "" = the first entry
	status:      string,   // "" while off
	status_kind: Status_Kind,
}

Panel_Model :: struct {
	params:       ^dsp.Params,
	capture:      []string, // [0] = "Default"
	playback:     []string, // [0] = "Auto (VB-Cable)"
	capture_sel:  int, // -1: the saved device is not in the list
	playback_sel: int,
	capture_saved:  string, // the saved names; "" = the first entry
	playback_saved: string,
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
	close:    bool,
	hide:     bool, // to the tray
	mute:     bool, // the Mute switch was flipped
	hotkey_set: bool, // bind hotkey (unbound = clear) to hotkey_action
	hotkey_action: config.Hotkey_Action,
	hotkey:   config.Hotkey,
	close_to_tray_flip: bool,
	open_config:        bool, // show the config file
	autostart_flip:     bool,
}
PANEL_NOTHING :: Panel_Result{capture = -1, playback = -1, monitor_dev = -1}

panel_init :: proc "contextless" (p: ^Panel) {
	p.in_db, p.out_db, p.peak_db, p.out_peak_db = METER_DB_MIN, METER_DB_MIN, METER_DB_MIN, METER_DB_MIN
	p.vad = -1
}

// One build of the window. veil may ask for a second build in the same frame, so results add up in
// res: start it at PANEL_NOTHING.
panel_view :: proc(c: ^v.Context, p: ^Panel, m: ^Panel_Model, res: ^Panel_Result) {
	if v.column(c, {width = v.fill(), height = v.fill()}) {
		title_bar(c, p, m, res)
		if v.row(c, {width = v.fill(), height = v.dip(CONTENT_H), pad = v.pad_xy(16, 0), gap = 12}) {
			meter(c, p, m, res)
			if v.column(c, {width = v.dip(CARD_W), height = v.fill(), gap = 8}, id = v.id_root("page", int(p.page))) {
				switch p.page {
				case .Main:     page_main(c, p, m, res)
				case .EQ:       page_eq(c, p, m, res)
				case .Advanced: page_advanced(c, p, m, res)
				case .Settings: page_settings(c, p, m, res)
				}
			}
		}
		if p.page != .Settings do p.capturing = false
		if v.row(c, {width = v.fill(), height = v.dip(FOOTER), pad = v.pad_xy(16, 0), align = .Center}) {
			buf: [96]u8
			line, kind := status_line(p, m, buf[:])
			ink := pal(c).sub // quiet when all is well, so the alerts stand out
			if kind != .Ok do ink = kind == .Warn ? pal(c).amber : pal(c).red
			text(c, line, c.theme.text[.Body], ink, v.fill())
		}
		// Last, so an open list or a capture takes Esc first.
		if v.shortcut(c, {key = .Escape}) {
			if p.page != .Main { p.page = .Main; c.rebuild = true }
			else do res.hide = true
		}
	}
}

// Audio trouble first, then what the other side hears: nothing, or the unprocessed mic.
@(private)
status_line :: proc(p: ^Panel, m: ^Panel_Model, buf: []u8) -> (string, Status_Kind) {
	switch {
	case m.status_kind != .Ok:
		return m.status, m.status_kind
	case m.muted:
		return "Muted: calls hear silence", .Error
	case panel_out_muted(m):
		// Waiting for the key is normal, so it isn't shown as a fault.
		key_buf: [64]u8
		n := copy(buf, "Push to talk: hold ")
		n += copy(buf[n:], hotkey_text(m.hotkeys[.Push_To_Talk], key_buf[:]))
		return string(buf[:n]), .Ok
	case m.params.bypass:
		return "Bypassed: sending your mic unprocessed", .Warn
	case p.ns_suspended:
		return "Noise suppression paused: CPU overloaded", .Warn
	case len(m.notice) > 0:
		return m.notice, .Warn
	}
	return m.status, .Ok
}

@(private)
title_bar :: proc(c: ^v.Context, p: ^Panel, m: ^Panel_Model, res: ^Panel_Result) {
	if v.row(c, {width = v.fill(), height = v.dip(HEADER), pad = {18, 0, 8, 0}, align = .Center}) {
		bar := v.parent_box(c)
		bar.region = .Caption
		if v.row(c, {gap = 2, align = .Center, height = v.dip(16)}) {
			for h in ([3]f32{8, 14, 10}) {
				b := v.box(c)
				b.width, b.height = v.dip(3), v.dip(h)
				b.paint = {fill = pal(c).accent, radii = 1.5}
			}
		}
		v.spacer(c, v.dip(9))
		text(c, "voz", c.theme.text[.Title], pal(c).text)
		v.spacer(c, v.dip(12))
		names := [Page]string{.Main = "Main", .EQ = "EQ", .Advanced = "Advanced", .Settings = "Settings"}
		for name, page in names {
			if tab(c, v.id_root("tab", int(page)), name, p.page == page) && p.page != page {
				p.page = page
				c.rebuild = true
			}
		}
		v.spacer(c, v.fill())
		// On, they name the state they are in.
		if state_button(c, v.id_root("bypass"), m.params.bypass ? "Bypassed" : "Bypass", m.params.bypass, pal(c).amber, pal(c).on_amber) {
			m.params.bypass = !m.params.bypass
			res.params = true
		}
		v.spacer(c, v.dip(8))
		if state_button(c, v.id_root("mute"), m.muted ? "Muted" : "Mute", m.muted, pal(c).mute, {255, 255, 255, 255}) do res.mute = true
		v.spacer(c, v.dip(8))
		if caption_button(c, v.id_root("minimize"), "\uE921", "Hide", .Minimize) do res.hide = true
		if caption_button(c, v.id_root("close"), "\uE8BB", "Close", .Close) do res.close = true
	}
}

// Quiet text, with a line under the page you're on.
@(private)
tab :: proc(c: ^v.Context, id: v.Id, name: string, selected: bool) -> bool {
	b := v.stack_box(c, id, .Row, {flags = {.Clickable, .Focusable}, height = v.dip(HEADER), pad = v.pad_xy(10, 0), align = .Center})
	b.ring = .Inside
	s := v.signal(c, b)
	if v.within(c, b) {
		t := v.frame_new(c, f32)
		t^ = v.anim(c, id, selected ? 1 : 0)
		text(c, name, c.theme.text[.Body], v.color_mix(pal(c).sub, pal(c).text, max(t^, s.hot_t)))
		b.draw_data = t
		b.draw = proc(c: ^v.Context, b: ^v.Box, l: ^vd.List) {
			k := c.scale
			line := vd.rect_snap({b.rect.x + 10 * k, b.rect.y + (HEADER - 9) * k, b.rect.w - 20 * k, 2 * k})
			vd.rect(l, line, v.color_alpha(pal(c).accent, (^f32)(b.draw_data)^), k)
		}
		v.box_describe(b, .Tab, name, "", selected ? {.Selected} : {})
	}
	return s.clicked
}

// Off it's an outline, so a fill means on.
@(private)
state_button :: proc(c: ^v.Context, id: v.Id, name: string, on: bool, fill, ink: Color) -> bool {
	b := v.stack_box(c, id, .Row, {flags = {.Clickable, .Focusable}, width = v.dip(78), height = v.dip(28), justify = .Center, align = .Center})
	b.ring = .Outside
	s := v.signal(c, b)
	p := pal(c)
	t := v.anim(c, id, on ? 1 : 0)
	off := v.color_mix(c.theme.dark ? p.bg : p.card, p.text, 0.08 * s.hot_t + 0.06 * s.down_t)
	b.paint = {
		fill = v.color_mix(off, v.color_mix(fill, p.bg, 0.12 * s.hot_t), t),
		stroke = v.color_mix(v.color_mix(p.bg, p.text, 0.18), fill, t),
		stroke_width = 1, radii = 5,
	}
	if v.within(c, b) {
		text(c, name, c.theme.text[.Body], on ? ink : p.text)
		v.box_describe(b, .Toggle, name, "", on ? {.Checked} : {})
	}
	return s.clicked
}

@(private)
caption_button :: proc(c: ^v.Context, id: v.Id, glyph, name: string, region: v.Region) -> bool {
	b := v.stack_box(c, id, .Row, {flags = {.Clickable, .Keep_Focus}, width = v.dip(40), height = v.dip(32), justify = .Center, align = .Center})
	b.region = region
	s := v.signal(c, b)
	colors := &c.theme.colors
	hot, down, ink := colors.hover, colors.down, pal(c).text
	if region == .Close do hot, down, ink = colors.close_hover, colors.close_down, colors.on_close
	b.paint = {fill = v.color_mix(v.color_alpha(hot, f32(hot[3]) / 255 * s.hot_t), down, s.down_t), radii = 5}
	if v.within(c, b) {
		g := v.box(c)
		v.box_text(c, g, glyph, {family = .Icon, size = 10, weight = 400, line_height = 10}, v.color_mix(pal(c).sub, ink, s.hot_t))
		v.box_describe(b, .Button, name)
	}
	return s.clicked
}

// Name and a device list, which shows the saved name when nothing in it is selected. Returns the picked entry, or -1.
@(private)
device_row :: proc(c: ^v.Context, id: v.Id, name: string, items: []string, sel: int, saved: string, warn: Color) -> (picked: int) {
	picked = -1
	if v.row(c, {width = v.fill(), height = v.dip(ROW_H), pad = v.pad_xy(CARD_PAD, 0), align = .Center}) {
		text(c, name, c.theme.text[.Body], pal(c).text, v.dip(NAME_W))
		list := v.combo(c, id, device_short(sel < 0 ? saved : items[sel]), name, width = v.fill())
		if warn[3] > 0 do list.box.paint.stroke = warn // the cause of the note above
		menu := v.combo_menu(id)
		if list.open do v.menu_open(c, menu, v.anchor_box(id, match_width = true))
		if v.menu(c, menu, name, v.dip(CARD_W - 2 * CARD_PAD - NAME_W)) {
			for item, i in items {
				if v.menu_item(c, item, {id = v.id_child(menu, "item", i), checked = i == sel}) && i != sel do picked = i
				if i == 0 && len(items) > 1 do v.menu_separator(c) // the first follows the system; the rest are devices
			}
		}
	}
	return
}

@(private) GATE_ROW :: "gate row"
@(private) COMP_ROW :: "comp row"

@(private)
page_main :: proc(c: ^v.Context, p: ^Panel, m: ^Panel_Model, res: ^Panel_Result) {
	pr, mm, d := m.params, &m.monitor, dsp.params_default()
	inks := pal(c)
	// Where the sound comes from and goes.
	if card(c, v.dip(194)) {
		refused := mm.on^ && mm.status_kind != .Ok && len(mm.status) > 0
		not_cable := !refused && m.playback_sel > 0 && !strings.contains(m.playback[m.playback_sel], "CABLE")
		note, ink := "", inks.amber
		if refused {
			note = mm.status // why you hear nothing
			if mm.status_kind == .Error do ink = inks.red
		} else if not_cable {
			note = "Output is not a cable, so calls won't hear voz"
		}
		card_head(c, "Devices", 34, note, ink)
		if i := device_row(c, v.id_root("capture"), "Microphone", m.capture, m.capture_sel, m.capture_saved, {}); i >= 0 do res.capture = i
		if i := device_row(c, v.id_root("playback"), "Output", m.playback, m.playback_sel, m.playback_saved, not_cable ? inks.amber : {}); i >= 0 do res.playback = i
		if i := device_row(c, v.id_root("monitor"), "Monitor", mm.devices, mm.sel, mm.saved, refused ? ink : {}); i >= 0 do res.monitor_dev = i
		out := setting(c, v.id_root("hear"), 38, {
			name = "Hear yourself", on = mm.on, value = mm.volume_db, line = true, dim_switch = refused,
			slider = {lo = dsp.MONITOR_DB_MIN, hi = dsp.MONITOR_DB_MAX, step = 0.5, unit = " dB", def = dsp.MONITOR_DB_DEFAULT, off = refused, note = refused ? "Paused" : ""},
		})
		res.monitor |= out.slid || out.switched
	}

	// The chain, in signal order. Bypass skips it but the rows stay editable.
	if card(c, v.fill()) {
		card_head(c, "Processing", 34, pr.bypass ? "Not applied while bypassed" : "", inks.amber)
		q := pr.bypass
		link := link_now(c)
		out := setting(c, v.id_root("input gain"), ROW_H, {name = "Input gain", value = &pr.input_gain_db, quiet = q, slider = {lo = -24, hi = 24, step = 0.5, unit = " dB", def = d.input_gain_db}})
		res.params |= out.slid
		out = setting(c, v.id_root("ns"), ROW_H, {name = "Noise suppression", on = &pr.ns_on, value = &pr.ns_strength, quiet = q, line = true, slider = {lo = 0, hi = 1, step = 0.05, mul = 100, unit = "%", def = d.ns_strength}})
		res.params |= out.slid || out.switched
		if out.switched && pr.ns_on do p.ns_suspended = false // re-enabling clears the overload notice
		out = setting(c, v.id_root(GATE_ROW), ROW_H, {name = "Gate", on = &pr.gate_on, value = &pr.gate_thresh_db, quiet = q, line = true, lit = link == .Gate, slider = {lo = METER_DB_MIN, hi = 0, step = 1, unit = " dB", def = d.gate_thresh_db}})
		res.params |= out.slid || out.switched
		out = setting(c, v.id_root(COMP_ROW), ROW_H, {name = "Compressor", on = &pr.comp_on, value = &pr.comp_thresh_db, quiet = q, line = true, lit = link == .Comp, slider = {lo = METER_DB_MIN, hi = 0, step = 1, unit = " dB", def = d.comp_thresh_db}})
		res.params |= out.slid || out.switched
		out = setting(c, v.id_root("output gain"), ROW_H, {name = "Output gain", value = &pr.output_gain_db, quiet = q, line = true, slider = {lo = -24, hi = 24, step = 0.5, unit = " dB", def = d.output_gain_db}})
		res.params |= out.slid
		out = setting(c, v.id_root("limiter"), ROW_H, {name = "Limiter", on = &pr.limiter_on, value = &pr.limiter_ceiling_db, quiet = q, line = true, slider = {lo = -12, hi = 0, step = 0.5, unit = " dB", def = d.limiter_ceiling_db}})
		res.params |= out.slid || out.switched
	}
}

// The EQ on its own page, so the graph has room: high-pass, the selected band, the graph.
@(private)
page_eq :: proc(c: ^v.Context, p: ^Panel, m: ^Panel_Model, res: ^Panel_Result) {
	pr, d := m.params, dsp.params_default()
	if card(c, v.fill()) {
		v.spacer(c, v.dip(4))
		out := setting(c, v.id_root("highpass"), ROW_H, {name = "High-pass", on = &pr.highpass_on, value = &pr.highpass_hz, slider = {lo = 20, hi = 300, step = 5, unit = " Hz", def = d.highpass_hz}})
		res.params |= out.slid || out.switched
		if pr.eq[p.eq_sel].kind == .Off do for b, i in pr.eq do if b.kind != .Off { p.eq_sel = i; break }
		eq_readout(c, pr.eq[p.eq_sel], p.eq_sel)
		if v.row(c, {width = v.fill(), pad = v.pad_xy(CARD_PAD, 0)}) {
			res.params |= eq_graph(c, pr, &p.eq_sel)
		}
		if v.row(c, {width = v.fill(), height = v.fill(), pad = v.pad_xy(CARD_PAD, 0), align = .Center}) {
			text(c, "Drag a point to move it, scroll to change Q, double-click to reset", c.theme.text[.Caption], pal(c).sub, v.fill())
		}
	}
}

@(private)
page_advanced :: proc(c: ^v.Context, p: ^Panel, m: ^Panel_Model, res: ^Panel_Result) {
	pr, d := m.params, dsp.params_default()
	HEAD :: 34
	ROW  :: f32(CONTENT_H - 2 * (HEAD + 6) - 8) / 7 // seven rows share the page, so neither card has a blank end
	if card(c, v.dip(HEAD + 3 * ROW + 6)) {
		card_head(c, "Gate", HEAD, on = pr.gate_on)
		off := !pr.gate_on
		out := setting(c, v.id_root("voice"), ROW, {name = "Voice detection", about = "Opens only for speech, not keys or fans", on = &pr.gate_voice, off = off})
		res.params |= out.switched
		if out.switched && pr.gate_voice do p.ns_suspended = false
		res.params |= setting(c, v.id_root("strictness"), ROW, {name = "Strictness", about = "How sure it must be that you're talking", value = &pr.gate_voice_thresh, off = off || !pr.gate_voice, line = true, slider = {lo = 0.05, hi = 0.95, step = 0.05, mul = 100, unit = "%", def = d.gate_voice_thresh}}).slid
		res.params |= setting(c, v.id_root("gate release"), ROW, {name = "Release", about = "How long it stays open after you stop", value = &pr.gate_release_ms, off = off, line = true, slider = {lo = 10, hi = 1000, step = 10, unit = " ms", def = d.gate_release_ms}}).slid
	}
	if card(c, v.fill()) {
		card_head(c, "Compressor", HEAD, on = pr.comp_on)
		off := !pr.comp_on
		res.params |= setting(c, v.id_root("ratio"), ROW, {name = "Ratio", about = "How hard loud parts are pulled down", value = &pr.comp_ratio, off = off, slider = {lo = 1, hi = 10, step = 0.1, unit = ":1", def = d.comp_ratio}}).slid
		res.params |= setting(c, v.id_root("makeup"), ROW, {name = "Makeup gain", about = "Brings the level back up after compression", value = &pr.comp_makeup_db, off = off, line = true, slider = {lo = 0, hi = 24, step = 0.5, unit = " dB", def = d.comp_makeup_db}}).slid
		res.params |= setting(c, v.id_root("attack"), ROW, {name = "Attack", about = "How fast it reacts to a loud sound", value = &pr.comp_attack_ms, off = off, line = true, slider = {lo = 0.5, hi = 100, step = 0.5, unit = " ms", def = d.comp_attack_ms}}).slid
		res.params |= setting(c, v.id_root("comp release"), ROW, {name = "Release", about = "How fast it lets go once it's quiet", value = &pr.comp_release_ms, off = off, line = true, slider = {lo = 10, hi = 1000, step = 10, unit = " ms", def = d.comp_release_ms}}).slid
	}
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
