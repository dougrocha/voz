package ui

// Hear yourself: plays what VB-Cable gets (about 20 ms late) on a second output, usually
// headphones. Lives on the main page; the host owns the device and this edits the settings.

Monitor_Model :: struct {
	on:          ^bool,
	volume_db:   ^f32,
	devices:     []string, // [0] = "Default"
	sel:         int,
	status:      string,   // "" while off
	status_kind: Status_Kind,
}

@(private) Monitor_Ctl :: enum u32 { On, Device, Volume }

@(private)
monitor_id :: #force_inline proc "contextless" (c: Monitor_Ctl) -> u32 { return u32(Ctl.Monitor_Base) + u32(c) }

// The monitor device dropdown, third in the devices card; the popup anchors here too.
@(private)
monitor_anchor :: proc "contextless" (RX, RW: f32) -> Rect {
	return {RX + ROW_SLIDER_X, HEADER + 116, RW - ROW_SLIDER_X - 16, 32}
}
