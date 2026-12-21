package ui_tests

import "core:testing"

import "../../dsp"
import "../../ui"
import vd "veil:draw"
import "veil:input"
import txt "veil:text"
import v "veil:ui"

// Drives the panel with made-up input and no window, GPU or fonts. Boxes are found by role and
// name, the way a screen reader would, so the tests don't depend on where things sit.
Rig :: struct {
	c:      v.Context,
	list:   vd.List,
	theme:  v.Theme,
	panel:  ui.Panel,
	model:  ui.Panel_Model,
	params: dsp.Params,
	mon_on: bool,
	mon_db: f32,
	now:    f64,
	active: bool,
	out:    v.Frame_Out,
}

rig_make :: proc(page := ui.Page.Main) -> ^Rig {
	r := new(Rig)
	v.init(&r.c, nil)
	r.c.measure = {nil, proc(data: rawptr, str: string, p: txt.Params, spans: []txt.Span) -> v.Vec2 {
		w := 7 * p.scale * f32(len(str))
		return {p.max_width > 0 ? min(w, p.max_width) : w, p.line_height}
	}}
	r.theme = ui.theme_make(true)
	r.params = dsp.params_default()
	r.mon_db = dsp.MONITOR_DB_DEFAULT
	r.now, r.active = 10, true
	ui.panel_init(&r.panel)
	r.panel.page = page
	@(static, rodata) capture := [3]string{"Default", "Microphone (Yeti)", "Line In (Realtek)"}
	@(static, rodata) playback := [3]string{"Auto (VB-Cable)", "Speakers (Realtek)", "Headphones (Arctis)"}
	r.model = {params = &r.params, capture = capture[:], playback = playback[:], status = "Running", autostart_allowed = true}
	r.model.monitor = {on = &r.mon_on, volume_db = &r.mon_db, devices = playback[:]}
	frame(r)
	frame(r)
	return r
}

rig_free :: proc(r: ^Rig) {
	v.destroy(&r.c)
	vd.list_destroy(&r.list)
	free(r)
}

// One frame as the host runs it: a second build when veil asks for one.
frame :: proc(r: ^Rig, events: ..input.Event) -> ui.Panel_Result {
	r.now += 1
	res := ui.PANEL_NOTHING
	for pass in 0 ..< 2 {
		v.begin(&r.c, {
			events = pass == 0 ? events : nil, size = {ui.PANEL_W, ui.PANEL_H}, scale = 1, now = r.now,
			window_active = r.active, theme = &r.theme, again = pass == 0,
		}, &r.list)
		ui.panel_view(&r.c, &r.panel, &r.model, &res)
		r.out = v.end(&r.c)
		if !r.out.rebuild do break
	}
	return res
}

box :: proc(t: ^testing.T, r: ^Rig, role: v.Role, name: string, loc := #caller_location) -> v.Rect {
	node, found := v.tree_find(r.out.tree, role, name)
	testing.expectf(t, found, "no %v named %q", role, name, loc = loc)
	return found ? node.rect : {}
}

middle :: proc(r: v.Rect) -> [2]f32 { return {r.x + r.w / 2, r.y + r.h / 2} }

press :: proc(r: ^Rig, at: [2]f32, clicks: u8 = 1) -> ui.Panel_Result {
	return frame(r, input.Mouse_Event{pos = at, button = .Left, down = true, clicks = clicks})
}
release :: proc(r: ^Rig, at: [2]f32) -> ui.Panel_Result {
	return frame(r, input.Mouse_Event{pos = at, button = .Left, clicks = 1})
}
click :: proc(r: ^Rig, at: [2]f32) -> ui.Panel_Result {
	frame(r, input.Mouse_Move{pos = at})
	press(r, at)
	return release(r, at)
}
wheel :: proc(r: ^Rig, at: [2]f32, notches: f32) -> ui.Panel_Result {
	return frame(r, input.Wheel_Event{pos = at, delta = {0, notches}})
}
key :: proc(r: ^Rig, k: input.Key, mods: input.Mods = {}) -> ui.Panel_Result {
	return frame(r, input.Key_Event{key = k, down = true, mods = mods})
}
