package ui

// Shortcuts page: global hotkeys. Placeholder until the shortcuts feature lands.
@(private)
page_shortcuts :: proc(ui: ^Ui, p: ^Panel, m: ^Panel_Model, RX, RW: f32) -> bool {
	if back_header(ui, u32(Ctl.Back), RX, HEADER + 16, "Shortcuts") do p.page = .Main
	return false
}
