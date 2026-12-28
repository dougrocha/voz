package icon

// Writes ui/voz.ico (and a preview PNG): the header's three-bar mark on a graphite tile.
//   odin run tools/icon -- <repo>/ui/voz.ico [preview.png]

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import stbi "vendor:stb/image"

SIZES :: [?]i32{16, 20, 24, 32, 40, 48, 64, 128, 256}

TILE   :: [3]f32{0x17, 0x19, 0x1D}
EDGE   :: [3]f32{0x2E, 0x32, 0x39}
ACCENT :: [3]f32{0xE4, 0xE5, 0xE2}

// How much of the pixel centred on p a rounded rect covers.
cover :: proc(p, pos, size: [2]f32, r: f32) -> f32 {
	q := [2]f32{abs(p.x - pos.x - size.x / 2) - size.x / 2 + r, abs(p.y - pos.y - size.y / 2) - size.y / 2 + r}
	out := [2]f32{max(q.x, 0), max(q.y, 0)}
	return clamp(0.5 - (math.sqrt(out.x * out.x + out.y * out.y) + min(max(q.x, q.y), 0) - r), 0, 1)
}

// Straight RGBA.
draw :: proc(s: i32, out: []u8) {
	f := f32(s)
	// The mark's bars are snapped to whole pixels so 16 px stays crisp.
	w := max(2, math.round(f * 0.12))
	g := max(1, math.round(f * 0.075))
	left := math.round((f - (3 * w + 2 * g)) / 2)
	edge := max(1, f / 64)
	for i in 0 ..< s * s {
		p := [2]f32{f32(i % s) + 0.5, f32(i / s) + 0.5}
		alpha := cover(p, 0, f, f * 0.22)
		color := TILE
		if s >= 32 { // an outline, half a pixel in
			line := cover(p, 0.5, f - 1, f * 0.22) - cover(p, 0.5 + edge, f - 1 - 2 * edge, f * 0.22 - edge)
			under := alpha * (1 - line)
			alpha = under + line
			if alpha > 0 do color = (TILE * under + EDGE * line) / alpha
		}
		for h_frac, bar in ([?]f32{0.33, 0.58, 0.42}) {
			h := math.round(f * h_frac)
			color = math.lerp(color, ACCENT, cover(p, {left + f32(bar) * (w + g), math.round((f - h) / 2)}, {w, h}, w / 2))
		}
		for ch in 0 ..< 3 do out[int(i) * 4 + ch] = u8(color[ch] + 0.5)
		out[i * 4 + 3] = u8(alpha * 255 + 0.5)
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
		rgba := make([]u8, s * s * 4)
		draw(s, rgba)
		pngs[i].buf = make([dynamic]u8)
		stbi.write_png_to_func(png_append, &pngs[i], s, s, 4, raw_data(rgba), c.ptrdiff_t(s * 4))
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
