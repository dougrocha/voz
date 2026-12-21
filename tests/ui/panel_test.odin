package ui_tests

import "core:testing"

import "../../config"
import "../../dsp"
import "../../ui"
import "veil:input"

@(test)
no_id_is_used_twice :: proc(t: ^testing.T) {
	for page in ui.Page {
		r := rig_make(page)
		defer rig_free(r)
		testing.expectf(t, r.out.duplicate_ids == 0, "%v: %d duplicate ids", page, r.out.duplicate_ids)
	}
}

@(test)
slider_drag_scroll_keys_and_reset :: proc(t: ^testing.T) {
	r := rig_make()
	defer rig_free(r)
	def := dsp.params_default().output_gain_db
	b := box(t, r, .Progress, "Output gain")
	mid := middle(b)

	res := press(r, {b.x + b.w - 1, mid.y})
	testing.expect(t, res.params && r.params.output_gain_db == 24, "a press jumps to the pointer")
	res = frame(r, input.Mouse_Move{pos = {b.x - 200, mid.y + 60}})
	testing.expect(t, res.params && r.params.output_gain_db == -24, "a drag goes on outside the slider and stops at the end")
	release(r, {b.x - 200, mid.y + 60})
	res = frame(r, input.Mouse_Move{pos = mid})
	testing.expect(t, !res.params && r.params.output_gain_db == -24, "nothing moves after the release")

	wheel(r, mid, 1)
	testing.expect_value(t, r.params.output_gain_db, -23.5)
	key(r, .Right)
	testing.expect_value(t, r.params.output_gain_db, -23)

	press(r, mid, 2)
	testing.expect(t, r.params.output_gain_db == def, "a double-click resets")
	frame(r, input.Mouse_Move{pos = {b.x + 3, mid.y}})
	release(r, {b.x + 3, mid.y})
	testing.expect(t, r.params.output_gain_db == def, "the second press doesn't drag it off again")
}

// Off, its slider can't be moved by accident.
@(test)
switched_off_row_holds_its_value :: proc(t: ^testing.T) {
	r := rig_make()
	defer rig_free(r)
	res := click(r, middle(box(t, r, .Toggle, "Limiter")))
	testing.expect(t, res.params && !r.params.limiter_on)
	at := middle(box(t, r, .Progress, "Limiter"))
	before := r.params.limiter_ceiling_db
	res = click(r, at)
	wheel(r, at, 1)
	testing.expect(t, !res.params && r.params.limiter_ceiling_db == before)
}

@(test)
threshold_handle_drag :: proc(t: ^testing.T) {
	r := rig_make()
	defer rig_free(r)
	start := r.params.gate_thresh_db
	at := middle(box(t, r, .Progress, "Gate threshold"))
	res := press(r, at)
	testing.expect(t, !res.params && r.params.gate_thresh_db == start, "a press alone doesn't move it")
	res = frame(r, input.Mouse_Move{pos = at + {0, -80}})
	testing.expect(t, res.params && r.params.gate_thresh_db > start, "up is louder")
	release(r, at + {0, -80})
	moved := box(t, r, .Progress, "Gate threshold")
	testing.expectf(t, abs(middle(moved).y - (at.y - 80)) < 5, "the handle follows the pointer: %v", moved)
	press(r, middle(moved), 2)
	testing.expect(t, r.params.gate_thresh_db == start, "a double-click resets")
}

@(test)
device_list_pick :: proc(t: ^testing.T) {
	r := rig_make()
	defer rig_free(r)
	click(r, middle(box(t, r, .Combo, "Output")))
	frame(r)
	res := click(r, middle(box(t, r, .Menu_Item, "Speakers (Realtek)")))
	testing.expect_value(t, res.playback, 1)
	testing.expect(t, res.capture < 0 && res.monitor_dev < 0)

	click(r, middle(box(t, r, .Combo, "Output")))
	frame(r)
	res = key(r, .Escape)
	testing.expect(t, !res.hide, "Esc closes the list first")
	frame(r)
	testing.expect(t, key(r, .Escape).hide, "then hides the window")
}

@(test)
escape_goes_back_to_main_first :: proc(t: ^testing.T) {
	r := rig_make(.EQ)
	defer rig_free(r)
	testing.expect(t, !key(r, .Escape).hide && r.panel.page == .Main)
	testing.expect(t, key(r, .Escape).hide)
}

@(test)
title_bar_buttons :: proc(t: ^testing.T) {
	r := rig_make()
	defer rig_free(r)
	click(r, middle(box(t, r, .Tab, "Settings")))
	testing.expect_value(t, r.panel.page, ui.Page.Settings)
	testing.expect(t, click(r, middle(box(t, r, .Toggle, "Bypass"))).params && r.params.bypass)
	testing.expect(t, click(r, middle(box(t, r, .Toggle, "Mute"))).mute)
	testing.expect(t, click(r, middle(box(t, r, .Button, "Hide"))).hide)
	testing.expect(t, click(r, middle(box(t, r, .Button, "Close"))).close)
}

// Dragging an EQ point moves its band; scrolling over it changes its width.
@(test)
eq_point_drag_and_scroll :: proc(t: ^testing.T) {
	r := rig_make(.EQ)
	defer rig_free(r)
	node := box(t, r, .Progress, "EQ band") // the first point; its band says where the graph is
	b0 := r.params.eq[0]
	graph := [2]f32{
		middle(node).x - ui.GRAPH_W * ui.log_pos(b0.freq_hz),
		middle(node).y - ui.GRAPH_H * (0.5 - b0.gain_db / (2 * ui.EQ_DB)),
	}
	point :: proc(graph: [2]f32, b: dsp.EQ_Band) -> [2]f32 {
		return graph + {ui.GRAPH_W * ui.log_pos(b.freq_hz), ui.GRAPH_H * (0.5 - b.gain_db / (2 * ui.EQ_DB))}
	}
	press(r, point(graph, r.params.eq[1]))
	testing.expect_value(t, r.panel.eq_sel, 1)

	// To the middle of the graph, 6 dB up, and let go.
	to := graph + {ui.GRAPH_W * 0.5, ui.GRAPH_H * (0.5 - 6 / (2 * ui.EQ_DB))}
	testing.expect(t, frame(r, input.Mouse_Move{pos = to}).params, "dragging reports a change")
	release(r, to)
	testing.expectf(t, r.params.eq[1].gain_db == 6, "gain follows the pointer: %v", r.params.eq[1].gain_db)
	testing.expectf(t, r.params.eq[1].freq_hz > 600 && r.params.eq[1].freq_hz < 660, "mid-graph is ~632 Hz on a 20 Hz-20 kHz log axis: %v", r.params.eq[1].freq_hz)
	testing.expect(t, r.params.eq[0] == b0, "other bands don't move")

	q := r.params.eq[1].q
	testing.expect(t, wheel(r, to, 1).params && r.params.eq[1].q > q, "scrolling up narrows it")
}

// Click a row on the Settings page, press keys: the panel reports the binding.
@(test)
shortcut_capture :: proc(t: ^testing.T) {
	r := rig_make(.Settings)
	defer rig_free(r)
	row :: proc(t: ^testing.T, r: ^Rig, name: string) -> [2]f32 { return middle(box(t, r, .Key_Recorder, name)) }

	click(r, row(t, r, "Mute"))
	testing.expect(t, r.panel.capturing && r.panel.capture_action == .Toggle_Mute, "a click starts capture")
	res := key(r, .Ctrl, {.Ctrl})
	testing.expect(t, !res.hotkey_set && r.panel.capture_mods == {.Ctrl}, "a modifier alone isn't a shortcut")
	key(r, .M)
	testing.expect(t, r.panel.capturing && r.panel.capture_refused, "a bare letter is refused")
	res = key(r, .M, {.Ctrl, .Alt})
	testing.expect(t, res.hotkey_set && res.hotkey_action == .Toggle_Mute && res.hotkey == config.Hotkey{{.Ctrl, .Alt}, .M})
	testing.expect(t, !r.panel.capturing, "capture ends")

	click(r, row(t, r, "Push to talk"))
	res = key(r, .Escape)
	testing.expect(t, !res.hotkey_set && !res.hide && !r.panel.capturing && r.panel.page == .Settings, "Esc cancels and stays on the page")

	click(r, row(t, r, "Push to talk"))
	res = key(r, .Backspace)
	testing.expect(t, res.hotkey_set && res.hotkey_action == .Push_To_Talk && res.hotkey.key == .None, "Backspace clears")

	// Enter and Space press a focused row; while it records they are keys like any other.
	click(r, row(t, r, "Push to talk"))
	res = key(r, .Enter, {.Ctrl})
	testing.expect(t, res.hotkey_set && res.hotkey == config.Hotkey{{.Ctrl}, .Enter})

	// Media keys and Print Screen, which reports only its release.
	click(r, row(t, r, "Push to talk"))
	res = frame(r, input.Key_Event{key = input.Key(0xB3), down = true})
	testing.expect(t, res.hotkey_set && res.hotkey.key == .Media_Play_Pause)
	click(r, row(t, r, "Push to talk"))
	res = frame(r, input.Key_Event{key = .Print_Screen, mods = {.Ctrl}})
	testing.expect(t, res.hotkey_set && res.hotkey == config.Hotkey{{.Ctrl}, .Print_Screen})

	click(r, row(t, r, "Bypass"))
	click(r, row(t, r, "Mute"))
	testing.expect(t, r.panel.capturing && r.panel.capture_action == .Toggle_Mute, "another row takes over")
	click(r, middle(box(t, r, .Toggle, "Close to tray")))
	testing.expect(t, !r.panel.capturing, "a click elsewhere cancels")

	click(r, row(t, r, "Bypass"))
	r.active = false
	frame(r, input.Focus_Event{})
	testing.expect(t, !r.panel.capturing, "leaving the window cancels")
}

@(test)
vk_key_round_trip :: proc(t: ^testing.T) {
	seen: map[u32]config.Key
	defer delete(seen)
	for k in config.Key {
		if k == .None do continue
		vk := ui.key_vk(k)
		testing.expectf(t, vk != 0, "%v has no virtual-key code", k)
		testing.expectf(t, ui.vk_key(vk) == k, "%v -> 0x%X -> %v", k, vk, ui.vk_key(vk))
		if other, dup := seen[vk]; dup do testing.expectf(t, false, "%v and %v share 0x%X", k, other, vk)
		seen[vk] = k
	}
	testing.expect(t, ui.vk_key(0) == .None)
	// Modifiers and Caps Lock are never the key of a shortcut.
	for vk in ([]u32{0x10, 0x11, 0x12, 0x14, 0x5B, 0x5C, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5}) {
		testing.expectf(t, ui.vk_key(vk) == .None, "0x%X should not be a key", vk)
	}
}
