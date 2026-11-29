package tests

import "core:testing"

import "../dsp"
import "../ui"

// Dragging an EQ point moves its band; scrolling over it changes its width.
@(test)
eq_point_drag_and_scroll :: proc(t: ^testing.T) {
	W, H :: 400, 160
	pixels := new([W * H]u32)
	defer free(pixels)
	gc := new(ui.Glyph_Cache)
	defer free(gc)
	canvas := ui.Canvas{px = &pixels[0], w = W, h = H}
	ui.canvas_full_clip(&canvas)
	fonts: ui.Fonts
	ui.fonts_init(&fonts, 1)
	u := ui.Ui{c = &canvas, gc = gc, f = &fonts, th = ui.theme_make(true), s = 1, mx = -1, my = -1}

	r := ui.Rect{0, 0, W, H}
	pr := dsp.params_default()
	sel := 0
	frame :: proc(u: ^ui.Ui, r: ui.Rect, pr: ^dsp.Params, sel: ^int) -> bool {
		ui.ui_begin(u)
		changed := ui.eq_graph(u, r, pr, sel)
		ui.ui_end(u)
		return changed
	}

	// Band 2 (index 1) is the 3 kHz +2 dB presence peak. Press on its point.
	b := pr.eq[1]
	u.mx = r.w * f32(ui.log_pos(b.freq_hz))
	u.my = r.h * (0.5 - b.gain_db / (2 * ui.EQ_DB))
	u.down, u.pressed = true, true
	frame(&u, r, &pr, &sel)
	testing.expect_value(t, sel, 1)

	// Drag to the left half, 6 dB up, and let go.
	u.mx, u.my = r.w * 0.5, r.h * (0.5 - 6 / (2 * ui.EQ_DB))
	testing.expect(t, frame(&u, r, &pr, &sel), "dragging reports a change")
	u.down, u.released = false, true
	frame(&u, r, &pr, &sel)
	testing.expectf(t, pr.eq[1].gain_db == 6, "gain follows the pointer: %v", pr.eq[1].gain_db)
	testing.expectf(t, pr.eq[1].freq_hz > 600 && pr.eq[1].freq_hz < 650, "mid-graph is ~632 Hz on a 20 Hz-20 kHz log axis: %v", pr.eq[1].freq_hz)
	testing.expect(t, pr.eq[0] == dsp.params_default().eq[0], "other bands don't move")

	// Scroll up over it: narrower (higher Q).
	q := pr.eq[1].q
	u.wheel = 1
	testing.expect(t, frame(&u, r, &pr, &sel))
	testing.expect(t, pr.eq[1].q > q)
}
