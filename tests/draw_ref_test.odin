package tests

import "core:math"
import "core:strconv"
import "core:testing"

import "../ui"

// Pins the pixels: the shape code as it was first written, one distance per pixel, kept here as
// the reference. ui's faster versions must give the same canvas for any rect, radius, colour and clip.

ref_span :: proc(c: ^ui.Canvas, r: ui.Rect, pad: f32) -> (x0, y0, x1, y1: i32) {
	x0 = max(i32(math.floor(r.x - pad)), c.clip.x0)
	y0 = max(i32(math.floor(r.y - pad)), c.clip.y0)
	x1 = min(i32(math.ceil(r.x + r.w + pad)), c.clip.x1)
	y1 = min(i32(math.ceil(r.y + r.h + pad)), c.clip.y1)
	return
}

ref_blend :: proc(dst: ^u32, col: ui.Color, cov: f32) {
	a := u32(f32(u32(col) >> 24) * cov + 0.5)
	if a == 0 do return
	if a >= 255 { dst^ = u32(col) | 0xFF000000; return }
	ia := 255 - a
	d, s := dst^, u32(col)
	rb := (s & 0x00FF00FF) * a + (d & 0x00FF00FF) * ia
	g  := (s & 0x0000FF00) * a + (d & 0x0000FF00) * ia
	rb = (rb + 0x00800080 + ((rb >> 8) & 0x00FF00FF)) >> 8
	g  = (g + 0x00008000 + ((g >> 8) & 0x0000FF00)) >> 8
	dst^ = 0xFF000000 | (rb & 0x00FF00FF) | (g & 0x0000FF00)
}

ref_sd_rbox :: proc(px, py, hx, hy, r: f32) -> f32 {
	qx := abs(px) - hx + r
	qy := abs(py) - hy + r
	if qx <= 0 || qy <= 0 do return max(qx, qy) - r
	return math.sqrt(qx * qx + qy * qy) - r
}

ref_fill_rrect :: proc(c: ^ui.Canvas, r: ui.Rect, radius: f32, col: ui.Color) {
	if r.w <= 0 || r.h <= 0 do return
	x0, y0, x1, y1 := ref_span(c, r, 1)
	hx, hy := r.w * 0.5, r.h * 0.5
	cx, cy := r.x + hx, r.y + hy
	rad := clamp(radius, 0, min(hx, hy))
	opaque := u32(col) >> 24 == 255
	for y in y0 ..< y1 {
		py := f32(y) + 0.5 - cy
		row := c.px[y * c.w:]
		sx0, sx1 := x1, x1
		if abs(py) <= hy - 0.5 {
			inset := abs(py) > hy - rad ? rad : 0
			sx0 = clamp(i32(math.ceil(r.x + inset)), x0, x1)
			sx1 = clamp(i32(math.floor(r.x + r.w - inset)), sx0, x1)
		}
		for x in x0 ..< sx0 {
			d := ref_sd_rbox(f32(x) + 0.5 - cx, py, hx, hy, rad)
			if d < 0.5 do ref_blend(&row[x], col, clamp(0.5 - d, 0, 1))
		}
		if opaque {
			for x in sx0 ..< sx1 do row[x] = u32(col)
		} else {
			for x in sx0 ..< sx1 do ref_blend(&row[x], col, 1)
		}
		for x in sx1 ..< x1 {
			d := ref_sd_rbox(f32(x) + 0.5 - cx, py, hx, hy, rad)
			if d < 0.5 do ref_blend(&row[x], col, clamp(0.5 - d, 0, 1))
		}
	}
}

ref_stroke_rrect :: proc(c: ^ui.Canvas, r: ui.Rect, radius, width: f32, col: ui.Color) {
	if r.w <= 0 || r.h <= 0 do return
	x0, y0, x1, y1 := ref_span(c, r, 1)
	hx, hy := r.w * 0.5, r.h * 0.5
	cx, cy := r.x + hx, r.y + hy
	rad := clamp(radius, 0, min(hx, hy))
	edge := i32(math.ceil(width)) + 2
	for y in y0 ..< y1 {
		py := f32(y) + 0.5 - cy
		row := c.px[y * c.w:]
		skip0, skip1 := x1, x1
		if abs(py) < hy - rad - width - 1 {
			skip0 = clamp(i32(math.floor(r.x)) + edge, x0, x1)
			skip1 = clamp(i32(math.ceil(r.x + r.w)) - edge, skip0, x1)
		}
		for x in x0 ..< skip0 {
			d := ref_sd_rbox(f32(x) + 0.5 - cx, py, hx, hy, rad)
			cov := clamp(0.5 - d, 0, 1) - clamp(0.5 - d - width, 0, 1)
			if cov > 0 do ref_blend(&row[x], col, cov)
		}
		for x in skip1 ..< x1 {
			d := ref_sd_rbox(f32(x) + 0.5 - cx, py, hx, hy, rad)
			cov := clamp(0.5 - d, 0, 1) - clamp(0.5 - d - width, 0, 1)
			if cov > 0 do ref_blend(&row[x], col, cov)
		}
	}
}

ref_fill_shadow :: proc(c: ^ui.Canvas, r: ui.Rect, radius, blur: f32, col: ui.Color) {
	x0, y0, x1, y1 := ref_span(c, r, blur + 1)
	hx, hy := r.w * 0.5, r.h * 0.5
	cx, cy := r.x + hx, r.y + hy
	rad := clamp(radius, 0, min(hx, hy))
	inv := 1 / max(blur, 0.5)
	for y in y0 ..< y1 {
		py := f32(y) + 0.5 - cy
		row := c.px[y * c.w:]
		for x in x0 ..< x1 {
			d := ref_sd_rbox(f32(x) + 0.5 - cx, py, hx, hy, rad)
			t := clamp(1 - d * inv, 0, 1)
			if t > 0 do ref_blend(&row[x], col, t * t)
		}
	}
}

ref_stroke_line :: proc(c: ^ui.Canvas, ax, ay, bx, by, width: f32, col: ui.Color) {
	hw := width * 0.5
	r := ui.Rect{min(ax, bx), min(ay, by), abs(bx - ax), abs(by - ay)}
	x0, y0, x1, y1 := ref_span(c, r, hw + 1)
	dx, dy := bx - ax, by - ay
	inv_len2 := 1 / max(dx * dx + dy * dy, 1e-6)
	for y in y0 ..< y1 {
		py := f32(y) + 0.5 - ay
		row := c.px[y * c.w:]
		for x in x0 ..< x1 {
			px := f32(x) + 0.5 - ax
			t := clamp((px * dx + py * dy) * inv_len2, 0, 1)
			ex, ey := px - dx * t, py - dy * t
			d := math.sqrt(ex * ex + ey * ey) - hw
			if d < 0.5 do ref_blend(&row[x], col, clamp(0.5 - d, 0, 1))
		}
	}
}

// ui's integer floor, ceil and round against math's, across the range pixels live in and beyond.
@(test)
int_rounding_matches_math :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, v: f32) -> bool {
		ok := ui.ifloor(v) == i32(math.floor(v)) && ui.iceil(v) == i32(math.ceil(v)) && ui.iround(v) == i32(math.round(v))
		testing.expectf(t, ok, "%v: floor %d/%d, ceil %d/%d, round %d/%d", v,
			ui.ifloor(v), i32(math.floor(v)), ui.iceil(v), i32(math.ceil(v)), ui.iround(v), i32(math.round(v)))
		return ok
	}
	// Every quarter step, and the floats just either side of it.
	for i in -40_000 ..= 40_000 {
		v := f32(i) * 0.25
		if !check(t, v) || !check(t, math.nextafter(v, max(f32))) || !check(t, math.nextafter(v, min(f32))) do return
	}
	rng := Lcg{9}
	for _ in 0 ..< 200_000 {
		if !check(t, lcg_next(&rng) * 5000) || !check(t, lcg_next(&rng) * 2e9) || !check(t, lcg_next(&rng) * 3) do return
	}
	for v in ([?]f32{0, -0.0, 0.5, -0.5, 1.5, -1.5, 2.5, -2.5, 0.49999997, -0.49999997, 8388607.5, -8388607.5, 16777216, 2147483520, -2147483648}) {
		if !check(t, v) do return
	}
}

// num_text keeps its answers; they must be the ones strconv gives, whatever was asked before.
@(test)
num_text_matches_strconv :: proc(t: ^testing.T) {
	plain :: proc(buf: []u8, v: f32, decimals: int) -> string {
		k := math.pow(f32(10), f32(decimals))
		r := math.round(v * k) / k
		if r == 0 do r = 0
		s := strconv.write_float(buf, f64(r), 'f', decimals, 32)
		if len(s) > 0 && s[0] == '+' do return s[1:]
		if len(s) > 0 && s[0] == '-' && len(s) + 2 <= len(buf) { // the panel shows a real minus
			n := copy(buf[3:], s[1:])
			copy(buf[:3], "−")
			return string(buf[:n + 3])
		}
		return s
	}
	rng := Lcg{10}
	a, b: [32]u8
	for i in 0 ..< 60_000 {
		v: f32
		switch i % 4 {
		case 0: v = math.round(lcg_next(&rng) * 60)        // dB steps
		case 1: v = math.round(lcg_next(&rng) * 120) / 2   // half dB
		case 2: v = lcg_next(&rng) * 20000                 // Hz
		case 3: v = lcg_next(&rng)
		}
		decimals := i % 3
		size := i % 5 == 0 ? 16 : 32
		got, want := ui.num_text(a[:size], v, decimals), plain(b[:size], v, decimals)
		if got != want {
			testing.expectf(t, false, "%v with %d decimals: %q, strconv gives %q", v, decimals, got, want)
			return
		}
	}
}

DRAW_W :: 112
DRAW_H :: 84

Draw_Pair :: struct {
	a, b:   ui.Canvas,
	pa, pb: [DRAW_W * DRAW_H]u32,
}

// A different opaque colour in every pixel, so a blend that lands one pixel off shows.
draw_pair_reset :: proc(p: ^Draw_Pair, rng: ^Lcg, clip: ui.Clip) {
	for &px, i in p.pa {
		rng.s = rng.s * 1664525 + 1013904223
		px = 0xFF000000 | (rng.s >> 8)
		p.pb[i] = px
	}
	p.a = {px = &p.pa[0], w = DRAW_W, h = DRAW_H, clip = clip}
	p.b = {px = &p.pb[0], w = DRAW_W, h = DRAW_H, clip = clip}
}

unit :: proc(rng: ^Lcg) -> f32 { return (lcg_next(rng) + 1) * 0.5 }

// Whole, half and arbitrary coordinates all matter: the UI produces each at some DPI scale.
coord :: proc(rng: ^Lcg, lo, hi: f32) -> f32 {
	v := lo + (hi - lo) * unit(rng)
	switch int(unit(rng) * 4) {
	case 0: return math.round(v)
	case 1: return math.round(v * 2) / 2
	case 2: return math.round(v * 4) / 4
	}
	return v
}

rand_color :: proc(rng: ^Lcg) -> ui.Color {
	rng.s = rng.s * 1664525 + 1013904223
	col := rng.s >> 8
	switch int(unit(rng) * 5) {
	case 0: return ui.Color(col | 0xFF000000)
	case 1: return ui.Color(col | 0x80000000)
	case 2: return ui.Color(col | 0x28000000)
	case 3: return ui.Color(col & 0x00FFFFFF)
	}
	return ui.Color(col | u32(unit(rng) * 255) << 24)
}

rand_clip :: proc(rng: ^Lcg) -> ui.Clip {
	if unit(rng) < 0.5 do return {0, 0, DRAW_W, DRAW_H}
	x0, y0 := i32(unit(rng) * DRAW_W), i32(unit(rng) * DRAW_H)
	return {x0, y0, min(x0 + i32(unit(rng) * DRAW_W), DRAW_W), min(y0 + i32(unit(rng) * DRAW_H), DRAW_H)}
}

rand_rect :: proc(rng: ^Lcg) -> ui.Rect {
	big := unit(rng) < 0.3
	return {coord(rng, -8, DRAW_W - 10), coord(rng, -8, DRAW_H - 10), coord(rng, 0, big ? 130 : 40), coord(rng, 0, big ? 100 : 30)}
}

rand_radius :: proc(rng: ^Lcg) -> f32 {
	switch int(unit(rng) * 4) {
	case 0: return 0
	case 1: return coord(rng, 0, 8)
	case 2: return coord(rng, 0, 60)
	}
	return -1
}

draw_pair_same :: proc(t: ^testing.T, p: ^Draw_Pair, what: string, i: int) -> bool {
	for px, k in p.pa {
		if px != p.pb[k] {
			testing.expectf(t, false, "%s case %d: pixel (%d, %d) is %x, reference %x", what, i, k % DRAW_W, k / DRAW_W, p.pb[k], px)
			return false
		}
	}
	return true
}

DRAW_CASES :: 6000

@(test)
fill_rrect_matches_reference :: proc(t: ^testing.T) {
	p := new(Draw_Pair)
	defer free(p)
	rng := Lcg{21}
	for i in 0 ..< DRAW_CASES {
		draw_pair_reset(p, &rng, rand_clip(&rng))
		r, radius, col := rand_rect(&rng), rand_radius(&rng), rand_color(&rng)
		// Circles and pills: the radius is half the size.
		if i % 5 == 0 { r.h = r.w; radius = r.w / 2 }
		if i % 7 == 0 do radius = min(r.w, r.h) / 2
		ref_fill_rrect(&p.a, r, radius, col)
		ui.fill_rrect(&p.b, r, radius, col)
		if !draw_pair_same(t, p, "fill_rrect", i) do return
	}
}

@(test)
stroke_rrect_matches_reference :: proc(t: ^testing.T) {
	p := new(Draw_Pair)
	defer free(p)
	rng := Lcg{22}
	for i in 0 ..< DRAW_CASES {
		draw_pair_reset(p, &rng, rand_clip(&rng))
		r, radius, col := rand_rect(&rng), rand_radius(&rng), rand_color(&rng)
		if i % 7 == 0 do radius = min(r.w, r.h) / 2
		width := coord(&rng, 0, 4)
		ref_stroke_rrect(&p.a, r, radius, width, col)
		ui.stroke_rrect(&p.b, r, radius, width, col)
		if !draw_pair_same(t, p, "stroke_rrect", i) do return
	}
}

@(test)
fill_shadow_matches_reference :: proc(t: ^testing.T) {
	p := new(Draw_Pair)
	defer free(p)
	rng := Lcg{23}
	for i in 0 ..< DRAW_CASES {
		draw_pair_reset(p, &rng, rand_clip(&rng))
		r, radius, col := rand_rect(&rng), rand_radius(&rng), rand_color(&rng)
		if i % 5 == 0 { r.h = r.w; radius = r.w / 2 }
		blur := coord(&rng, 0, 20)
		if i % 17 == 0 do r.w = -r.w // nothing stops a caller: the shadow still has to match
		ref_fill_shadow(&p.a, r, radius, blur, col)
		ui.fill_shadow(&p.b, r, radius, blur, col)
		if !draw_pair_same(t, p, "fill_shadow", i) do return
	}
}

@(test)
stroke_line_matches_reference :: proc(t: ^testing.T) {
	p := new(Draw_Pair)
	defer free(p)
	rng := Lcg{24}
	for i in 0 ..< DRAW_CASES {
		draw_pair_reset(p, &rng, rand_clip(&rng))
		ax, ay := coord(&rng, -8, DRAW_W + 8), coord(&rng, -8, DRAW_H + 8)
		bx, by := coord(&rng, -8, DRAW_W + 8), coord(&rng, -8, DRAW_H + 8)
		// Mostly short segments, as the EQ curve and the chevrons draw; some horizontal or a dot.
		if i % 2 == 0 { bx = ax + coord(&rng, -3, 3); by = ay + coord(&rng, -6, 6) }
		if i % 11 == 0 do by = ay
		if i % 13 == 0 { bx = ax; by = ay }
		width, col := coord(&rng, 0.5, 5), rand_color(&rng)
		ref_stroke_line(&p.a, ax, ay, bx, by, width, col)
		ui.stroke_line(&p.b, ax, ay, bx, by, width, col)
		if !draw_pair_same(t, p, "stroke_line", i) do return
	}
}
