package tests

import "core:testing"

import "../config"
import "../dsp"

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
