package ui

import "../dsp"

// Monitor page: hear yourself. Plays the processed voice (what VB-Cable gets) on a second
// output, usually headphones. The host owns the device; this page edits the settings.

Monitor_Model :: struct {
	on:          ^bool,
	volume_db:   ^f32,
	devices:     []string, // [0] = "Default output"
	sel:         int,
	status:      string,   // "" while off
	status_kind: Status_Kind,
}

@(private) Monitor_Ctl :: enum u32 { On, Device, Volume }

@(private)
monitor_id :: #force_inline proc "contextless" (c: Monitor_Ctl) -> u32 { return u32(Ctl.Monitor_Base) + u32(c) }

@(private) MONITOR_CARD_Y :: HEADER + 40

// The device dropdown; the popup anchors here too.
@(private)
monitor_anchor :: proc "contextless" (RX, RW: f32) -> Rect {
	return {RX + 112, MONITOR_CARD_Y + 50, RW - 112 - 14, 32}
}

@(private)
page_monitor :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32) -> bool {
	th := &ui.th
	mm := &m.monitor
	changed := false
	if back_header(ui, u32(Ctl.Back), RX, HEADER + 16, "Monitor") do p.page = .Main

	y: f32 = MONITOR_CARD_Y
	card(ui, {RX, y, RW, 134})
	changed |= toggle(ui, monitor_id(.On), RX + 16, y + 26, "Hear yourself", mm.on)
	anchor := monitor_anchor(RX, RW)
	label(ui, &ui.f.body, RX + 16, anchor.y + 16, "Device", th.text)
	if dropdown(ui, monitor_id(.Device), anchor, mm.devices[mm.sel]) { p.popup = .Monitor; p.scroll = max(mm.sel - 3, 0) }
	changed |= slider_row(ui, Ctl(monitor_id(.Volume)), RX, RW, anchor.y + anchor.h + 26, "Volume", mm.volume_db,
		dsp.MONITOR_DB_MIN, dsp.MONITOR_DB_MAX, 0.5, " dB", mm.on^)
	y += 134 + 8

	card(ui, {RX, y, RW, 92})
	status, kind := mm.status, mm.status_kind
	dot := kind == .Ok ? th.green : (kind == .Warn ? th.amber : th.red)
	if len(status) == 0 do status, dot = "Off", th.disabled
	fill_circle(ui.c, (RX + 20) * ui.s, (y + 24) * ui.s, 4 * ui.s, dot)
	label(ui, &ui.f.body, RX + 32, y + 24, status, len(mm.status) == 0 ? th.sub : th.text, .Left, RW - 48)
	label(ui, &ui.f.caption, RX + 16, y + 50, "Use headphones: speakers feed back into the mic.", th.sub, .Left, RW - 32)
	label(ui, &ui.f.caption, RX + 16, y + 70, "You hear what apps get from VB-Cable, about 20 ms late.", th.faint, .Left, RW - 32)
	return changed
}
