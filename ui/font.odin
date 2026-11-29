package ui

import "core:os"
import stbtt "vendor:stb/truetype"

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
		if data, err := os.read_entire_file(path, context.allocator); err == nil { FONT_REGULAR = data; break }
	}
	for path in FONT_FILES_SEMIBOLD {
		if data, err := os.read_entire_file(path, context.allocator); err == nil { FONT_SEMIBOLD = data; break }
	}
	if FONT_SEMIBOLD == nil do FONT_SEMIBOLD = FONT_REGULAR
}

Font_Impl :: struct {
	info:  stbtt.fontinfo,
	scale: f32,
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
font_init :: proc(f: ^Font, id: u8, data: []u8, px: f32) -> bool {
	f.id, f.px = id, px
	if !stbtt.InitFont(&f.impl.info, raw_data(data), stbtt.GetFontOffsetForIndex(raw_data(data), 0)) do return false
	f.impl.scale = stbtt.ScaleForMappingEmToPixels(&f.impl.info, px)
	asc, desc, gap: i32
	stbtt.GetFontVMetrics(&f.impl.info, &asc, &desc, &gap)
	f.ascent  = f32(asc) * f.impl.scale
	f.descent = -f32(desc) * f.impl.scale
	return true
}

@(private)
font_raster :: proc(f: ^Font, cp: rune, out: []u8, stride: i32) -> (r: Raster, ok: bool) {
	g := stbtt.FindGlyphIndex(&f.impl.info, cp)
	if g == 0 && cp != ' ' do return {}, false
	adv, lsb: i32
	stbtt.GetGlyphHMetrics(&f.impl.info, g, &adv, &lsb)
	r.adv = f32(adv) * f.impl.scale
	x0, y0, x1, y1: i32
	stbtt.GetGlyphBitmapBox(&f.impl.info, g, f.impl.scale, f.impl.scale, &x0, &y0, &x1, &y1)
	w, h := x1 - x0, y1 - y0
	if w <= 0 || h <= 0 || w > stride || h > stride do return r, true
	stbtt.MakeGlyphBitmap(&f.impl.info, raw_data(out), w, h, stride, f.impl.scale, f.impl.scale, g)
	r.w, r.h, r.ox, r.oy = w, h, x0, y0
	return r, true
}
