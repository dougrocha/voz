package ui

import "base:runtime"
import "core:os"
import stbtt "vendor:stb/truetype"

// Glyph cache: one fixed 8-bit atlas + open-addressed table. Glyphs are rasterized on first
// use by stb_truetype and shelf-packed. When the atlas or table fills up, the whole cache
// resets (rare: a DPI change does it too).

ATLAS       :: 512
GLYPH_SLOTS :: 2048 // power of two
SCRATCH     :: 128  // max glyph bitmap side
QUICK_FONTS :: 8    // font ids below this get the ASCII shortcut

// The system UI font: Segoe UI Variable on Windows 11, Segoe UI before that. It can't be
// shipped, so it's read from the fonts folder once. Weights come from separate files because
// stb_truetype only draws a variable font's default instance.
@(private) FONT_FILES_REGULAR  := [?]string{"C:/Windows/Fonts/SegUIVar.ttf", "C:/Windows/Fonts/segoeui.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"}
@(private) FONT_FILES_SEMIBOLD := [?]string{"C:/Windows/Fonts/seguisb.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"}
@(private) FONT_REGULAR, FONT_SEMIBOLD: []u8

// Reads the font files. Call once before heap allocation is locked; fonts_init calls it if needed.
fonts_load :: proc() {
	if FONT_REGULAR != nil do return
	for path in FONT_FILES_REGULAR {
		if data, err := os.read_entire_file(path, runtime.heap_allocator()); err == nil { FONT_REGULAR = data; break }
	}
	for path in FONT_FILES_SEMIBOLD {
		if data, err := os.read_entire_file(path, runtime.heap_allocator()); err == nil { FONT_SEMIBOLD = data; break }
	}
	if FONT_SEMIBOLD == nil do FONT_SEMIBOLD = FONT_REGULAR
}

Font :: struct {
	id:      u8,  // 1..255, part of the cache key
	px:      f32, // size, part of a recorded text command
	ascent:  f32, // baseline offset from the top of the line box
	descent: f32,
	info:    stbtt.fontinfo,
	scale:   f32,
}

// Sets up every font for DPI scale s. Call again on a DPI change, then reset the glyph cache.
fonts_init :: proc(f: ^Fonts, s: f32) {
	fonts_load()
	font_init(&f.body,         1, FONT_REGULAR,  14 * s)
	font_init(&f.strong,       2, FONT_SEMIBOLD, 14 * s)
	font_init(&f.caption,      3, FONT_REGULAR,  12 * s)
	font_init(&f.small,        4, FONT_REGULAR,  10.5 * s)
	font_init(&f.small_strong, 5, FONT_SEMIBOLD, 10.5 * s)
	font_init(&f.title,        6, FONT_SEMIBOLD, 15 * s)
}

@(private)
font_init :: proc(f: ^Font, id: u8, data: []u8, px: f32) {
	f.id, f.px = id, px
	if !stbtt.InitFont(&f.info, raw_data(data), stbtt.GetFontOffsetForIndex(raw_data(data), 0)) do return
	f.scale = stbtt.ScaleForMappingEmToPixels(&f.info, px)
	asc, desc, gap: i32
	stbtt.GetFontVMetrics(&f.info, &asc, &desc, &gap)
	f.ascent  = f32(asc) * f.scale
	f.descent = -f32(desc) * f.scale
}

// Rasterizes cp into out (stride bytes a row). ok is false when the font has no such glyph.
@(private)
font_raster :: proc "contextless" (f: ^Font, cp: rune, out: []u8, stride: i32) -> (r: Raster, ok: bool) {
	g := stbtt.FindGlyphIndex(&f.info, cp)
	if g == 0 && cp != ' ' do return {}, false
	adv, lsb: i32
	stbtt.GetGlyphHMetrics(&f.info, g, &adv, &lsb)
	r.adv = f32(adv) * f.scale
	x0, y0, x1, y1: i32
	stbtt.GetGlyphBitmapBox(&f.info, g, f.scale, f.scale, &x0, &y0, &x1, &y1)
	w, h := x1 - x0, y1 - y0
	if w <= 0 || h <= 0 || w > stride || h > stride do return r, true
	stbtt.MakeGlyphBitmap(&f.info, raw_data(out), w, h, stride, f.scale, f.scale, g)
	r.w, r.h, r.ox, r.oy = w, h, x0, y0
	return r, true
}

Glyph :: struct {
	key:    u32, // 0 = empty slot
	x, y:   u16, // atlas position
	w, h:   u16,
	ox, oy: i16, // bitmap offset from pen position on the baseline
	adv:    f32,
}

Glyph_Cache :: struct {
	atlas:   [ATLAS * ATLAS]u8,
	slots:   [GLYPH_SLOTS]Glyph,
	count:   int,
	shelf_x: i32,
	shelf_y: i32,
	shelf_h: i32,
	luts:    [2]Alpha_Lut, // [0] for opaque text, [1] for whichever other alpha was drawn last
	quick:   [QUICK_FONTS][128]u16, // slot + 1 of an ASCII glyph, by font id; 0 = not looked up yet
}

// What blend() makes of each atlas coverage value for one text alpha: the float work is done
// once per alpha instead of once per pixel.
Alpha_Lut :: struct {
	alpha: u32,
	ready: bool,
	a:     [256]u8,
}

@(private)
alpha_lut :: proc "contextless" (gc: ^Glyph_Cache, col: Color) -> ^[256]u8 {
	alpha := u32(col) >> 24
	l := &gc.luts[alpha == 255 ? 0 : 1]
	if !l.ready || l.alpha != alpha {
		for &v, i in l.a do v = u8(u32(f32(alpha) * (f32(i) * (1.0 / 255)) + 0.5))
		l.alpha, l.ready = alpha, true
	}
	return &l.a
}

// A glyph rasterized into a caller-provided scratch bitmap.
Raster :: struct {
	w, h:   i32,
	ox, oy: i32,
	adv:    f32,
}

glyph_cache_reset :: proc "contextless" (gc: ^Glyph_Cache) {
	gc.slots = {}
	gc.quick = {}
	gc.count = 0
	gc.shelf_x, gc.shelf_y, gc.shelf_h = 0, 0, 0
}

@(private)
glyph_get :: proc "contextless" (gc: ^Glyph_Cache, f: ^Font, cp: rune) -> Glyph {
	// Nearly every lookup is ASCII in one of the six fonts: those skip the hash probe.
	ascii := u32(cp) < 128 && f.id < QUICK_FONTS
	if ascii {
		if q := gc.quick[f.id][cp]; q != 0 do return gc.slots[q - 1]
	}
	key := u32(f.id) << 24 | (u32(cp) & 0x00FFFFFF)
	mask := u32(GLYPH_SLOTS - 1)
	i := (key * 2654435761) >> 21 & mask
	for {
		s := &gc.slots[i]
		if s.key == key {
			if ascii do gc.quick[f.id][cp] = u16(i + 1)
			return s^
		}
		if s.key == 0 do break
		i = (i + 1) & mask
	}

	// Miss: rasterize into scratch, then pack.
	scratch: [SCRATCH * SCRATCH]u8
	r, ok := font_raster(f, cp, scratch[:], SCRATCH)
	if !ok {
		if cp != '?' do return glyph_get(gc, f, '?')
		return {}
	}
	if gc.count >= GLYPH_SLOTS * 3 / 4 do glyph_cache_reset(gc)
	if gc.shelf_x + r.w > ATLAS { gc.shelf_x = 0; gc.shelf_y += gc.shelf_h + 1; gc.shelf_h = 0 }
	if gc.shelf_y + r.h > ATLAS {
		glyph_cache_reset(gc)
		return glyph_get(gc, f, cp) // table is empty now; this can't recurse again
	}
	g := Glyph{
		key = key,
		x = u16(gc.shelf_x), y = u16(gc.shelf_y),
		w = u16(r.w), h = u16(r.h),
		ox = i16(r.ox), oy = i16(r.oy),
		adv = r.adv,
	}
	for row in 0 ..< r.h {
		copy(gc.atlas[(gc.shelf_y + row) * ATLAS + gc.shelf_x:][:r.w], scratch[row * SCRATCH:][:r.w])
	}
	gc.shelf_x += r.w + 1
	gc.shelf_h = max(gc.shelf_h, r.h)

	i = (key * 2654435761) >> 21 & mask
	for gc.slots[i].key != 0 do i = (i + 1) & mask
	gc.slots[i] = g
	gc.count += 1
	return g
}

// Draws s with its baseline at y. Returns the pen x after the last glyph.
draw_text :: proc "contextless" (c: ^Canvas, gc: ^Glyph_Cache, f: ^Font, x, y: f32, s: string, col: Color) -> f32 {
	if recording(c) {
		if pen, ok := record_text(c, gc, f, x, y, s, col); ok do return pen
	}
	pen := x
	by := iround(y)
	lut := alpha_lut(gc, col)
	solid := u32(col) | 0xFF000000
	for cp in s {
		g := glyph_get(gc, f, cp)
		if g.w > 0 {
			gx := iround(pen) + i32(g.ox)
			gy := by + i32(g.oy)
			x0, y0 := max(gx, c.clip.x0), max(gy, c.clip.y0)
			x1, y1 := min(gx + i32(g.w), c.clip.x1), min(gy + i32(g.h), c.clip.y1)
			for py in y0 ..< y1 {
				src := gc.atlas[(i32(g.y) + py - gy) * ATLAS + i32(g.x):]
				row := c.px[py * c.w:]
				for px in x0 ..< x1 {
					a := u32(lut[src[px - gx]])
					if a == 0 do continue
					if a == 255 do row[px] = solid
					else do blend_alpha(&row[px], u32(col), a)
				}
			}
		}
		pen += g.adv
	}
	return pen
}

// The pixels draw_text would touch, and the pen position it would return.
@(private)
text_bounds :: proc "contextless" (gc: ^Glyph_Cache, f: ^Font, x, y: f32, s: string) -> (b: Clip, pen: f32) {
	pen = x
	by := iround(y)
	b = {max(i32), max(i32), min(i32), min(i32)}
	for cp in s {
		g := glyph_get(gc, f, cp)
		if g.w > 0 {
			gx := iround(pen) + i32(g.ox)
			gy := by + i32(g.oy)
			b = {min(b.x0, gx), min(b.y0, gy), max(b.x1, gx + i32(g.w)), max(b.y1, gy + i32(g.h))}
		}
		pen += g.adv
	}
	return
}

text_width :: proc(gc: ^Glyph_Cache, f: ^Font, s: string) -> f32 {
	w: f32
	for cp in s do w += glyph_get(gc, f, cp).adv
	return w
}

// Longest prefix of s that fits in max_w with a trailing "…"; the whole string if it fits.
text_fit :: proc(gc: ^Glyph_Cache, f: ^Font, s: string, max_w: f32) -> (prefix: string, ellipsis: bool) {
	if text_width(gc, f, s) <= max_w do return s, false
	budget := max_w - glyph_get(gc, f, '…').adv
	w: f32
	for cp, i in s {
		w += glyph_get(gc, f, cp).adv
		if w > budget do return s[:i], true
	}
	return s, false
}

// Draws text vertically centered on cy, aligned left/center/right of x.
Align :: enum u8 { Left, Center, Right }

draw_label :: proc(c: ^Canvas, gc: ^Glyph_Cache, f: ^Font, x, cy: f32, s: string, col: Color, align := Align.Left, max_w: f32 = 0) {
	text := s
	ell := false
	if max_w > 0 do text, ell = text_fit(gc, f, s, max_w)
	x0 := x
	if align != .Left { // only these need the width up front
		w := text_width(gc, f, text)
		if ell do w += glyph_get(gc, f, '…').adv
		x0 = align == .Center ? x - w * 0.5 : x - w
	}
	base := cy + (f.ascent - f.descent) * 0.5 // optical center of the line box
	pen := draw_text(c, gc, f, x0, base, text, col)
	if ell do draw_text(c, gc, f, pen, base, "…", col)
}
