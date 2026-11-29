package tests

import "core:testing"

import "../config"
import "../dsp"
import "../ui"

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

@(test)
shortcut_capture_rules :: proc(t: ^testing.T) {
	ok :: config.hotkey_bindable
	testing.expect(t, !ok({}), "nothing pressed")
	testing.expect(t, !ok({{}, .B}), "a bare letter would eat typing")
	testing.expect(t, !ok({{.Shift}, .B}), "Shift+B is a capital B")
	testing.expect(t, !ok({{}, .Num5}))
	testing.expect(t, !ok({{}, .Space}))
	testing.expect(t, !ok({{.Shift}, .Enter}))
	testing.expect(t, ok({{.Ctrl}, .B}))
	testing.expect(t, ok({{.Alt, .Shift}, .Num5}))
	testing.expect(t, ok({{.Super}, .Space}))
	testing.expect(t, ok({{}, .F9}), "F-keys may be bare")
	testing.expect(t, ok({{}, .F24}))
	testing.expect(t, ok({{}, .Pause}))
	testing.expect(t, ok({{}, .Media_Play_Pause}))
	testing.expect(t, ok({{.Shift}, .Volume_Mute}))
	testing.expect(t, !ok({{.Alt}, .F4}), "Alt+F4 closes windows everywhere")
	testing.expect(t, !ok({{.Ctrl}, .Escape}))
	testing.expect(t, ok({{.Ctrl, .Alt}, .F4}))
}

@(test)
shortcut_assign_moves_a_duplicate :: proc(t: ^testing.T) {
	hk: [config.Hotkey_Action]config.Hotkey
	ctrl_m := config.Hotkey{{.Ctrl}, .M}
	config.hotkey_assign(&hk, .Toggle_Mute, ctrl_m)
	config.hotkey_assign(&hk, .Push_To_Talk, ctrl_m)
	testing.expect(t, hk[.Push_To_Talk] == ctrl_m)
	testing.expect(t, hk[.Toggle_Mute].key == .None, "the old holder loses it")
	config.hotkey_assign(&hk, .Toggle_Bypass, {})
	testing.expect(t, hk[.Push_To_Talk] == ctrl_m, "clearing one leaves the others")
}

@(test)
shortcut_keys_in_toml :: proc(t: ^testing.T) {
	c := config.config_default()
	for hk in c.hotkeys do testing.expect(t, hk.key == .None, "nothing is bound by default")
	config.config_parse("[hotkeys]\ntoggle_mute = \"Ctrl+Alt+M\"\npush_to_talk = \"F13\"\n", &c)
	testing.expect(t, c.hotkeys[.Toggle_Mute] == config.Hotkey{{.Ctrl, .Alt}, .M})
	testing.expect(t, c.hotkeys[.Push_To_Talk] == config.Hotkey{{}, .F13})
}

// Mute silences the output after a short ramp, in bypass too, and the output comes back.
@(test)
chain_mute_zeroes_output :: proc(t: ^testing.T) {
	for bypass in ([]bool{false, true}) {
		p := dsp.params_default()
		p.bypass = bypass
		p.gate_on = false
		ch: dsp.Chain
		dsp.chain_init(&ch, &p, FS)

		buf: [480]f32
		fill :: proc(buf: []f32) { for &s, i in buf do s = i % 2 == 0 ? 0.5 : -0.5 }
		fill(buf[:])
		dsp.chain_process(&ch, buf[:])
		testing.expect(t, ch.out_peak > 0.1, "sound before mute")

		p.mute = true
		dsp.chain_apply_params(&ch, &p, FS)
		fill(buf[:])
		dsp.chain_process(&ch, buf[:]) // 10 ms: the 5 ms ramp ends inside this block
		testing.expect(t, buf[len(buf) - 1] == 0, "silent by the end of the first muted block")
		prev := abs(buf[0])
		for s in buf[1:] {
			testing.expect(t, abs(s) <= prev + 1e-6, "ramps down, no jump")
			prev = abs(s)
		}
		for _ in 0 ..< 3 {
			fill(buf[:])
			dsp.chain_process(&ch, buf[:])
			for s in buf do testing.expect(t, s == 0)
			testing.expect(t, ch.out_peak == 0, "OUT meter reads silence")
			testing.expect(t, ch.in_peak > 0.1, "IN meter still works")
		}

		p.mute = false
		dsp.chain_apply_params(&ch, &p, FS)
		fill(buf[:])
		dsp.chain_process(&ch, buf[:])
		fill(buf[:])
		dsp.chain_process(&ch, buf[:])
		testing.expect(t, ch.out_peak > 0.1, "sound after unmute")
	}
}

// A chain that starts muted (push-to-talk bound) never lets a sample through.
@(test)
chain_starts_muted :: proc(t: ^testing.T) {
	p := dsp.params_default()
	p.mute = true
	ch: dsp.Chain
	dsp.chain_init(&ch, &p, FS)
	buf: [480]f32
	for &s in buf do s = 0.5
	dsp.chain_process(&ch, buf[:])
	for s in buf do testing.expect(t, s == 0)
}

// Click a row on the Shortcuts page, press keys: the panel reports the binding.
@(test)
shortcuts_page_capture :: proc(t: ^testing.T) {
	W :: i32(ui.PANEL_W); H :: i32(ui.PANEL_H)
	pixels := make([]u32, W * H)
	defer delete(pixels)
	gc := new(ui.Glyph_Cache)
	defer free(gc)
	canvas := ui.Canvas{px = raw_data(pixels), w = W, h = H}
	ui.canvas_full_clip(&canvas)
	fonts: ui.Fonts
	ui.fonts_init(&fonts, 1)
	u := ui.Ui{c = &canvas, gc = gc, f = &fonts, th = ui.theme_make(false), s = 1, mx = -1, my = -1}
	panel: ui.Panel
	ui.panel_init(&panel)
	panel.page = .Shortcuts
	params := dsp.params_default()
	names := []string{"Default"}
	m := ui.Panel_Model{params = &params, capture = names, playback = names, status = "Running", status_kind = .Ok}

	click :: proc(u: ^ui.Ui, p: ^ui.Panel, m: ^ui.Panel_Model, x, y: f32) {
		u.mx, u.my = x, y
		u.down, u.pressed = true, true
		ui.panel_frame(u, p, m)
		u.down, u.released = false, true
		ui.panel_frame(u, p, m)
	}
	key :: proc(u: ^ui.Ui, p: ^ui.Panel, m: ^ui.Panel_Model, mods: config.Hotkey_Mods, k: config.Key) -> ui.Panel_Result {
		u.mods, u.key = mods, k
		return ui.panel_frame(u, p, m)
	}
	row :: proc(a: config.Hotkey_Action) -> f32 { return ui.HEADER + 40 + 56 + 6 + 22 + 44 * f32(a) } // row centers

	click(&u, &panel, &m, 400, row(.Toggle_Mute))
	testing.expect(t, panel.capturing && panel.capture_action == .Toggle_Mute, "a click starts capture")

	res := key(&u, &panel, &m, {.Ctrl}, .None)
	testing.expect(t, !res.hotkey_set && panel.capturing, "a modifier alone isn't a shortcut")
	res = key(&u, &panel, &m, {}, .M)
	testing.expect(t, !res.hotkey_set && panel.capturing && panel.capture_refused, "a bare letter is refused")
	res = key(&u, &panel, &m, {.Ctrl, .Alt}, .M)
	testing.expect(t, res.hotkey_set && res.hotkey_action == .Toggle_Mute && res.hotkey == config.Hotkey{{.Ctrl, .Alt}, .M})
	testing.expect(t, !panel.capturing, "capture ends")

	click(&u, &panel, &m, 400, row(.Push_To_Talk))
	res = key(&u, &panel, &m, {}, .Escape)
	testing.expect(t, !res.hotkey_set && !panel.capturing, "Esc cancels")

	click(&u, &panel, &m, 400, row(.Push_To_Talk))
	res = key(&u, &panel, &m, {}, .Backspace)
	testing.expect(t, res.hotkey_set && res.hotkey_action == .Push_To_Talk && res.hotkey.key == .None, "Backspace clears")

	click(&u, &panel, &m, 400, row(.Toggle_Bypass))
	click(&u, &panel, &m, 400, 20)
	testing.expect(t, !panel.capturing, "a click elsewhere cancels")

	click(&u, &panel, &m, 400, row(.Toggle_Bypass))
	testing.expect(t, ui.panel_escape(&panel) && !panel.capturing && panel.page == .Shortcuts, "Esc from the host cancels, stays on the page")
}
