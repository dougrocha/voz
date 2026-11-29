package ui

import "../dsp"

// Monitor page: hear yourself. Plays what VB-Cable gets (about 20 ms late) on a second output,
// usually headphones. The host owns the device; this page edits the settings.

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
	return {RX + 112, MONITOR_CARD_Y + 48, RW - 112 - 14, 32}
}

@(private)
page_monitor :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32) -> bool {
	th := &ui.th
	mm := &m.monitor
	changed := false
	if back_header(ui, u32(Ctl.Back), RX, HEADER + 16, "Monitor") do p.page = .Main

	y: f32 = MONITOR_CARD_Y
	card(ui, {RX, y, RW, 132})
	changed |= toggle(ui, monitor_id(.On), RX + 16, y + 26, "Hear yourself", mm.on)

	// State at the right of the toggle: a dot, plus words only when something is wrong.
	if mm.on^ {
		warn := mm.status_kind != .Ok && len(mm.status) > 0
		dot := warn ? (mm.status_kind == .Warn ? th.amber : th.red) : th.green
		dx := RX + RW - 20
		if warn {
			label(ui, &ui.f.caption, dx - 12, y + 26, mm.status, dot, .Right, RW - 200)
		}
		fill_circle(ui.c, dx * ui.s, (y + 26) * ui.s, 4 * ui.s, dot)
	}

	anchor := monitor_anchor(RX, RW)
	label(ui, &ui.f.body, RX + 16, anchor.y + 16, "Output", mm.on^ ? th.text : th.disabled)
	if dropdown(ui, monitor_id(.Device), anchor, mm.devices[mm.sel]) { p.popup = .Monitor; p.scroll = max(mm.sel - 3, 0) }
	changed |= slider_row(ui, Ctl(monitor_id(.Volume)), RX, RW, anchor.y + anchor.h + 24, "Volume", mm.volume_db,
		dsp.MONITOR_DB_MIN, dsp.MONITOR_DB_MAX, 0.5, " dB", mm.on^)
	return changed
}
