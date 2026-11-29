package ui

// Monitor page: hear yourself. Placeholder until the monitor feature lands.
@(private)
page_monitor :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32) -> bool {
	if back_header(ui, u32(Ctl.Back), RX, HEADER + 16, "Monitor") do p.page = .Main
	return false
}
