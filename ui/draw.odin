package ui

import "core:math"

// Software 2D: a 32-bit BGRA canvas (Win32 DIB layout, 0xAARRGGBB), antialiased shapes by
// signed distance coverage. Portable; no allocation. Everything is clipped to canvas.clip.
//
// Every shape is defined by one distance per pixel (sd_rbox). The loops below skip that work
// only where the answer is known without it: rows the shape can't reach, and runs of pixels
// that provably share one coverage. tests/draw_ref_test.odin holds the plain per-pixel
// versions and checks these give the same pixels.

Color :: distinct u32 // 0xAARRGGBB

rgb :: #force_inline proc "contextless" (r, g, b: u8) -> Color {
	return Color(0xFF000000 | u32(r) << 16 | u32(g) << 8 | u32(b))
}

with_alpha :: #force_inline proc "contextless" (c: Color, a: f32) -> Color {
	return Color(u32(c) & 0x00FFFFFF | u32(clamp(a, 0, 1) * 255 + 0.5) << 24)
}

// Linear mix in sRGB space (fine for UI tints).
mix :: proc "contextless" (a, b: Color, t: f32) -> Color {
	ch :: proc "contextless" (a, b: Color, shift: u32, t: f32) -> u32 {
		x := f32((u32(a) >> shift) & 0xFF)
		y := f32((u32(b) >> shift) & 0xFF)
		return u32(x + (y - x) * t + 0.5) << shift
	}
	return Color(ch(a, b, 24, t) | ch(a, b, 16, t) | ch(a, b, 8, t) | ch(a, b, 0, t))
}

Rect :: struct { x, y, w, h: f32 }

Clip :: struct { x0, y0, x1, y1: i32 } // half-open, physical pixels

Canvas :: struct {
	px:   [^]u32, // top-down rows
	w, h: i32,
	clip: Clip,
	rec:  ^Recorder, // optional: between canvas_begin and canvas_end, shapes are recorded instead (record.odin)
}

canvas_full_clip :: proc "contextless" (c: ^Canvas) { c.clip = {0, 0, c.w, c.h} }

rect_contains :: #force_inline proc "contextless" (r: Rect, x, y: f32) -> bool {
	return x >= r.x && y >= r.y && x < r.x + r.w && y < r.y + r.h
}

rect_inset :: #force_inline proc "contextless" (r: Rect, d: f32) -> Rect {
	return {r.x + d, r.y + d, r.w - 2 * d, r.h - 2 * d}
}

// Every pixel a shape on r can touch when its coverage reaches `pad` past the edge.
@(private)
bounds :: #force_inline proc "contextless" (r: Rect, pad: f32) -> Clip {
	return {
		ifloor(r.x - pad), ifloor(r.y - pad),
		iceil(r.x + r.w + pad), iceil(r.y + r.h + pad),
	}
}

// Bounding box of r (+pad) intersected with the clip, in pixels.
@(private)
span :: #force_inline proc "contextless" (c: ^Canvas, r: Rect, pad: f32) -> (x0, y0, x1, y1: i32) {
	b := bounds(r, pad)
	return max(b.x0, c.clip.x0), max(b.y0, c.clip.y0), min(b.x1, c.clip.x1), min(b.y1, c.clip.y1)
}

// dst = col over dst, with coverage in [0, 1]. dst is always opaque.
@(private)
blend :: #force_inline proc "contextless" (dst: ^u32, col: Color, cov: f32) {
	a := u32(f32(u32(col) >> 24) * cov + 0.5)
	if a == 0 do return
	if a >= 255 { dst^ = u32(col) | 0xFF000000; return }
	blend_alpha(dst, u32(col), a)
}

// The blend itself, for an alpha in 1..254.
@(private)
blend_alpha :: #force_inline proc "contextless" (dst: ^u32, s, a: u32) {
	ia := 255 - a
	d := dst^
	rb := (s & 0x00FF00FF) * a + (d & 0x00FF00FF) * ia
	g  := (s & 0x0000FF00) * a + (d & 0x0000FF00) * ia
	rb = (rb + 0x00800080 + ((rb >> 8) & 0x00FF00FF)) >> 8 // exact /255
	g  = (g + 0x00008000 + ((g >> 8) & 0x0000FF00)) >> 8
	dst^ = 0xFF000000 | (rb & 0x00FF00FF) | (g & 0x0000FF00)
}

// blend() for every pixel of row[x0:x1] at one coverage: the alpha is worked out once.
@(private)
blend_run :: proc "contextless" (row: [^]u32, x0, x1: i32, col: Color, cov: f32) {
	a := u32(f32(u32(col) >> 24) * cov + 0.5)
	if a == 0 do return
	if a >= 255 {
		v := u32(col) | 0xFF000000
		for x in x0 ..< x1 do row[x] = v
		return
	}
	for x in x0 ..< x1 do blend_alpha(&row[x], u32(col), a)
}

// Signed distance to a rounded box centered at the origin (half size hx, hy).
// Only corner pixels pay for the sqrt.
@(private)
sd_rbox :: #force_inline proc "contextless" (px, py, hx, hy, r: f32) -> f32 {
	qx := abs(px) - hx + r
	qy := abs(py) - hy + r
	if qx <= 0 || qy <= 0 do return max(qx, qy) - r
	return math.sqrt(qx * qx + qy * qy) - r
}

// The pixels of [x0, x1) whose qx (sd_rbox's horizontal term, same arithmetic) is <= lim.
// qx only grows away from cx, so they form one run: guess its ends, then settle each end with
// the exact test. Callers use it for runs where sd_rbox depends on the row alone.
@(private)
qx_run :: proc "contextless" (x0, x1: i32, cx, hx, rad, lim: f32) -> (a, b: i32) {
	within :: #force_inline proc "contextless" (x: i32, cx, hx, rad, lim: f32) -> bool {
		return abs(f32(x) + 0.5 - cx) - hx + rad <= lim
	}
	e := hx - rad + lim
	if !(e >= 0) || x0 >= x1 do return x0, x0
	a = iceil(clamp(cx - e - 0.5, f32(x0), f32(x1)))
	b = max(ifloor(clamp(cx + e + 0.5, f32(x0), f32(x1))), a)
	for a < b && !within(a, cx, hx, rad, lim) do a += 1
	for b > a && !within(b - 1, cx, hx, rad, lim) do b -= 1
	if a == b do return a, a
	for a > x0 && within(a - 1, cx, hx, rad, lim) do a -= 1
	for b < x1 && within(b, cx, hx, rad, lim) do b += 1
	return
}

// i32(math.floor(v)), i32(math.ceil(v)) and i32(math.round(v)) for any v an i32 holds: the same
// integers, without math's bit-by-bit versions, which the row and glyph loops call constantly.
ifloor :: #force_inline proc "contextless" (v: f32) -> i32 {
	i := i32(v)
	return f32(i) > v ? i - 1 : i
}

iceil :: #force_inline proc "contextless" (v: f32) -> i32 {
	i := i32(v)
	return f32(i) < v ? i + 1 : i
}

// Halves round away from zero, as math.round does.
iround :: #force_inline proc "contextless" (v: f32) -> i32 {
	i := i32(v)
	frac := v - f32(i)
	return frac >= 0.5 ? i + 1 : (frac <= -0.5 ? i - 1 : i)
}

// A whole number small enough that every pixel-centre sum in sd_rbox is exact.
@(private)
whole :: #force_inline proc "contextless" (v: f32) -> bool {
	return abs(v) < 1 << 20 && f32(i32(v)) == v
}

fill_rect :: proc "contextless" (c: ^Canvas, r: Rect, col: Color) {
	fill_rrect(c, r, 0, col)
}

fill_rrect :: proc "contextless" (c: ^Canvas, r: Rect, radius: f32, col: Color) {
	if recording(c) && record_shape(c, .Fill, r, radius, 0, col, bounds(r, 1)) do return
	if r.w <= 0 || r.h <= 0 do return
	x0, y0, x1, y1 := span(c, r, 1)
	if x0 >= x1 || y0 >= y1 do return

	// A square-cornered rect on whole pixels: each pixel centre is at least half a pixel inside
	// or outside every edge, so coverage is exactly 1 inside and 0 outside.
	if radius <= 0 && whole(r.x) && whole(r.y) && whole(r.w) && whole(r.h) {
		ix0, ix1 := max(i32(r.x), x0), min(i32(r.x + r.w), x1)
		for y in max(i32(r.y), y0) ..< min(i32(r.y + r.h), y1) do blend_run(c.px[y * c.w:], ix0, ix1, col, 1)
		return
	}

	hx, hy := r.w * 0.5, r.h * 0.5
	cx, cy := r.x + hx, r.y + hy
	rad := clamp(radius, 0, min(hx, hy))
	edge :: #force_inline proc "contextless" (row: [^]u32, x0, x1: i32, cx, py, hx, hy, rad: f32, col: Color) {
		for x in x0 ..< x1 {
			d := sd_rbox(f32(x) + 0.5 - cx, py, hx, hy, rad)
			if d < 0.5 do blend(&row[x], col, clamp(0.5 - d, 0, 1))
		}
	}
	// The solid span of a row beside the straight edges, and of a row level with the corners.
	flat0 := clamp(iceil(r.x), x0, x1)
	flat1 := clamp(ifloor(r.x + r.w), flat0, x1)
	round0 := clamp(iceil(r.x + rad), x0, x1)
	round1 := clamp(ifloor(r.x + r.w - rad), round0, x1)
	for y in y0 ..< y1 {
		py := f32(y) + 0.5 - cy
		row := c.px[y * c.w:]
		// Solid span: pixel centers at least 0.5 px inside every edge. Corner rows narrow it.
		if abs(py) <= hy - 0.5 {
			corner := abs(py) > hy - rad
			sx0, sx1 := corner ? round0 : flat0, corner ? round1 : flat1
			edge(row, x0, sx0, cx, py, hx, hy, rad, col)
			blend_run(row, sx0, sx1, col, 1)
			edge(row, sx1, x1, cx, py, hx, hy, rad, col)
			continue
		}
		// A top or bottom edge row. No pixel on it is nearer the shape than d_row, and between
		// the corners every pixel is exactly that far: one coverage for the run.
		qy := abs(py) - hy + rad
		d_row := qy - rad
		if d_row >= 0.5 do continue
		zx0, zx1 := x0, x0
		if rad >= 0 do zx0, zx1 = qx_run(x0, x1, cx, hx, rad, min(qy, 0))
		edge(row, x0, zx0, cx, py, hx, hy, rad, col)
		blend_run(row, zx0, zx1, col, clamp(0.5 - d_row, 0, 1))
		edge(row, zx1, x1, cx, py, hx, hy, rad, col)
	}
}

// Border of `width` drawn inside the shape's edge.
stroke_rrect :: proc "contextless" (c: ^Canvas, r: Rect, radius, width: f32, col: Color) {
	if recording(c) && record_shape(c, .Stroke, r, radius, width, col, bounds(r, 1)) do return
	if r.w <= 0 || r.h <= 0 do return
	x0, y0, x1, y1 := span(c, r, 1)
	if x0 >= x1 || y0 >= y1 do return
	hx, hy := r.w * 0.5, r.h * 0.5
	cx, cy := r.x + hx, r.y + hy
	rad := clamp(radius, 0, min(hx, hy))
	edge := iceil(width) + 2
	side :: #force_inline proc "contextless" (row: [^]u32, x0, x1: i32, cx, py, hx, hy, rad, width: f32, col: Color) {
		for x in x0 ..< x1 {
			d := sd_rbox(f32(x) + 0.5 - cx, py, hx, hy, rad)
			cov := clamp(0.5 - d, 0, 1) - clamp(0.5 - d - width, 0, 1)
			if cov > 0 do blend(&row[x], col, cov)
		}
	}
	skip0 := clamp(ifloor(r.x) + edge, x0, x1)
	skip1 := clamp(iceil(r.x + r.w) - edge, skip0, x1)
	for y in y0 ..< y1 {
		py := f32(y) + 0.5 - cy
		row := c.px[y * c.w:]
		// Rows clear of the top/bottom border and corners only touch the left/right edges.
		if abs(py) < hy - rad - width - 1 {
			side(row, x0, skip0, cx, py, hx, hy, rad, width, col)
			side(row, skip1, x1, cx, py, hx, hy, rad, width, col)
			continue
		}
		// Top and bottom bands: as in fill_rrect, the run between the corners has one distance.
		qy := abs(py) - hy + rad
		d_row := qy - rad
		zx0, zx1 := x0, x0
		if rad >= 0 && width >= 0 {
			if d_row >= 0.5 do continue
			zx0, zx1 = qx_run(x0, x1, cx, hx, rad, min(qy, 0))
		}
		side(row, x0, zx0, cx, py, hx, hy, rad, width, col)
		cov := clamp(0.5 - d_row, 0, 1) - clamp(0.5 - d_row - width, 0, 1)
		if cov > 0 do blend_run(row, zx0, zx1, col, cov)
		side(row, zx1, x1, cx, py, hx, hy, rad, width, col)
	}
}

// Soft shadow: coverage falls off over `blur` pixels outside the shape.
fill_shadow :: proc "contextless" (c: ^Canvas, r: Rect, radius, blur: f32, col: Color) {
	if recording(c) && record_shape(c, .Shadow, r, radius, blur, col, bounds(r, blur + 1)) do return
	x0, y0, x1, y1 := span(c, r, blur + 1)
	if x0 >= x1 || y0 >= y1 do return
	hx, hy := r.w * 0.5, r.h * 0.5
	cx, cy := r.x + hx, r.y + hy
	rad := clamp(radius, 0, min(hx, hy))
	inv := 1 / max(blur, 0.5)
	side :: #force_inline proc "contextless" (row: [^]u32, x0, x1: i32, cx, py, hx, hy, rad, inv: f32, col: Color) {
		for x in x0 ..< x1 {
			d := sd_rbox(f32(x) + 0.5 - cx, py, hx, hy, rad)
			t := clamp(1 - d * inv, 0, 1)
			if t > 0 do blend(&row[x], col, t * t)
		}
	}
	// A rect with a negative size has no inside for the shortcuts below to rely on.
	plain := !(rad >= 0)
	for y in y0 ..< y1 {
		py := f32(y) + 0.5 - cy
		row := c.px[y * c.w:]
		if plain {
			side(row, x0, x1, cx, py, hx, hy, rad, inv, col)
			continue
		}
		// d_row is the least distance on the row; if the shadow has faded out there, the row is empty.
		qy := abs(py) - hy + rad
		d_row := qy - rad
		t_row := clamp(1 - d_row * inv, 0, 1)
		if !(t_row > 0) do continue
		// Beside the straight edges every pixel inside the shape is at full strength; above and
		// below the corners' centres the run between them has the row's distance.
		lim: f32 = qy <= 0 ? rad : 0
		t: f32 = qy <= 0 ? 1 : t_row
		zx0, zx1 := qx_run(x0, x1, cx, hx, rad, lim)
		side(row, x0, zx0, cx, py, hx, hy, rad, inv, col)
		blend_run(row, zx0, zx1, col, t * t)
		side(row, zx1, x1, cx, py, hx, hy, rad, inv, col)
	}
}

fill_circle :: proc "contextless" (c: ^Canvas, cx, cy, radius: f32, col: Color) {
	fill_rrect(c, {cx - radius, cy - radius, 2 * radius, 2 * radius}, radius, col)
}

// Antialiased capsule from (ax, ay) to (bx, by).
stroke_line :: proc "contextless" (c: ^Canvas, ax, ay, bx, by, width: f32, col: Color) {
	hw := width * 0.5
	r := Rect{min(ax, bx), min(ay, by), abs(bx - ax), abs(by - ay)}
	if recording(c) && record_shape(c, .Line, {ax, ay, bx, by}, width, 0, col, bounds(r, hw + 1)) do return
	x0, y0, x1, y1 := span(c, r, hw + 1)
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
			if d < 0.5 do blend(&row[x], col, clamp(0.5 - d, 0, 1))
		}
	}
}

// Down-pointing chevron centered at (cx, cy), `size` = half width.
chevron_down :: proc "contextless" (c: ^Canvas, cx, cy, size, width: f32, col: Color) {
	stroke_line(c, cx - size, cy - size * 0.5, cx, cy + size * 0.5, width, col)
	stroke_line(c, cx, cy + size * 0.5, cx + size, cy - size * 0.5, width, col)
}

chevron_right :: proc "contextless" (c: ^Canvas, cx, cy, size, width: f32, col: Color) {
	stroke_line(c, cx - size * 0.5, cy - size, cx + size * 0.5, cy, width, col)
	stroke_line(c, cx + size * 0.5, cy, cx - size * 0.5, cy + size, width, col)
}

chevron_left :: proc "contextless" (c: ^Canvas, cx, cy, size, width: f32, col: Color) {
	stroke_line(c, cx + size * 0.5, cy - size, cx - size * 0.5, cy, width, col)
	stroke_line(c, cx - size * 0.5, cy, cx + size * 0.5, cy + size, width, col)
}
