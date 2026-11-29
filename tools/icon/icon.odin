package icon

// Writes ui/voz.ico (and a preview PNG): the header's three-bar mark on a graphite tile.
//   odin run tools/icon -- <repo>/ui/voz.ico [preview.png]
// Drawn with the panel's own renderer, so it matches the app. The canvas is opaque, so each
// size is drawn on black and on white and the alpha is recovered from the difference.

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import stbi "vendor:stb/image"

import "../../ui"

SIZES :: [?]i32{16, 20, 24, 32, 40, 48, 64, 128, 256}

TILE   :: 0xFF17191D // theme dark card
EDGE   :: 0xFF2E3239 // theme dark popup_line
ACCENT :: 0xFFE4E5E2 // theme dark accent

draw :: proc(cv: ^ui.Canvas, s: i32, bg: u32) {
	for i in 0 ..< s * s do cv.px[i] = bg
	f := f32(s)
	ui.fill_rrect(cv, {0, 0, f, f}, f * 0.22, ui.Color(TILE))
	if s >= 32 do ui.stroke_rrect(cv, {0.5, 0.5, f - 1, f - 1}, f * 0.22, max(1, f / 64), ui.Color(EDGE))

	// Header mark: bar heights 8 : 14 : 10, width 3, gap 2. Snapped to whole pixels so 16 px
	// stays crisp.
	w := max(2, math.round(f * 0.12))
	g := max(1, math.round(f * 0.075))
	x := math.round((f - (3 * w + 2 * g)) / 2)
	for h_frac in ([?]f32{0.33, 0.58, 0.42}) {
		h := math.round(f * h_frac)
		y := math.round((f - h) / 2)
		ui.fill_rrect(cv, {x, y, w, h}, w / 2, ui.Color(ACCENT))
		x += w + g
	}
}

// Straight RGBA from the black and white renders: alpha = 1 - (white - black), colour = black / alpha.
to_rgba :: proc(black, white: []u32, out: []u8) {
	for i in 0 ..< len(black) {
		b, w := black[i], white[i]
		bg := f32((b >> 8) & 0xFF)
		a := 1 - (f32((w >> 8) & 0xFF) - bg) / 255
		a = clamp(a, 0, 1)
		ch :: proc(v: u32, shift: u32, a: f32) -> u8 {
			if a <= 0 do return 0
			return u8(clamp(f32((v >> shift) & 0xFF) / a + 0.5, 0, 255))
		}
		out[i * 4 + 0] = ch(b, 16, a)
		out[i * 4 + 1] = ch(b, 8, a)
		out[i * 4 + 2] = ch(b, 0, a)
		out[i * 4 + 3] = u8(a * 255 + 0.5)
	}
}

Png :: struct { buf: [dynamic]u8 }

png_append :: proc "c" (ctx: rawptr, data: rawptr, size: c.int) {
	context = {}
	p := (^Png)(ctx)
	context.allocator = p.buf.allocator
	append(&p.buf, ..([^]u8)(data)[:size])
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: icon <out.ico> [preview.png]")
		os.exit(1)
	}
	sizes := SIZES
	pngs: [len(SIZES)]Png
	for s, i in sizes {
		black, white := make([]u32, s * s), make([]u32, s * s)
		cb := ui.Canvas{px = raw_data(black), w = s, h = s}; ui.canvas_full_clip(&cb)
		cw := ui.Canvas{px = raw_data(white), w = s, h = s}; ui.canvas_full_clip(&cw)
		draw(&cb, s, 0xFF000000)
		draw(&cw, s, 0xFFFFFFFF)
		rgba := make([]u8, s * s * 4)
		to_rgba(black, white, rgba)
		pngs[i].buf = make([dynamic]u8)
		stbi.write_png_to_func(png_append, &pngs[i], s, s, 4, raw_data(rgba), s * 4)
		if i == len(sizes) - 1 && len(os.args) > 2 {
			_ = os.write_entire_file(os.args[2], pngs[i].buf[:])
		}
	}

	// ICO: 6-byte header, a 16-byte entry per image, then the PNG data (Vista+ reads PNG entries).
	ico := make([dynamic]u8)
	put16 :: proc(b: ^[dynamic]u8, v: u16) { append(b, u8(v), u8(v >> 8)) }
	put32 :: proc(b: ^[dynamic]u8, v: u32) { append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)) }
	put16(&ico, 0); put16(&ico, 1); put16(&ico, u16(len(sizes)))
	offset := u32(6 + 16 * len(sizes))
	for s, i in sizes {
		append(&ico, u8(s == 256 ? 0 : s), u8(s == 256 ? 0 : s), 0, 0)
		put16(&ico, 1); put16(&ico, 32)
		put32(&ico, u32(len(pngs[i].buf))); put32(&ico, offset)
		offset += u32(len(pngs[i].buf))
	}
	for p in pngs do append(&ico, ..p.buf[:])
	if err := os.write_entire_file(os.args[1], ico[:]); err != nil {
		fmt.eprintln("can't write", os.args[1], err)
		os.exit(1)
	}
	fmt.printf("wrote %s: %d sizes, %d bytes\n", os.args[1], len(sizes), len(ico))
}
