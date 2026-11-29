package ui

import win "core:sys/windows"

// GDI glyph rasterizer: hinted grayscale outlines straight from the system font, rendered into
// our scratch buffer. No allocation, real Segoe UI Variable weights.

Font_Impl :: struct {
	hfont: win.HFONT,
}

@(private) GGO_GRAY8_BITMAP :: 6
@(private) GDI_ERROR        :: 0xFFFFFFFF

@(private) FIXED :: struct { fract: u16, value: i16 }
@(private) MAT2 :: struct { eM11, eM12, eM21, eM22: FIXED }
@(private) GLYPHMETRICS :: struct {
	gmBlackBoxX, gmBlackBoxY: u32,
	gmptGlyphOrigin:          win.POINT,
	gmCellIncX, gmCellIncY:   i16,
}

foreign import gdi32 "system:Gdi32.lib"
@(private, default_calling_convention = "system")
foreign gdi32 {
	GetGlyphOutlineW :: proc(hdc: win.HDC, uChar: u32, fuFormat: u32, lpgm: ^GLYPHMETRICS, cjBuffer: u32, pvBuffer: rawptr, lpmat2: ^MAT2) -> u32 ---
	GetTextFaceW     :: proc(hdc: win.HDC, c: i32, lpName: [^]u16) -> i32 ---
}

@(private) g_glyph_dc: win.HDC // memory DC used only for glyph queries (UI thread)

// Creates the font at `px` em pixels. Tries each face in order (Win11's Segoe UI Variable first).
font_init_gdi :: proc(f: ^Font, id: u8, px: f32, weight: i32, faces: []win.wstring) -> bool {
	if g_glyph_dc == nil do g_glyph_dc = win.CreateCompatibleDC(nil)
	font_destroy(f)
	f.id, f.px = id, px
	for face, i in faces {
		h := win.CreateFontW(-i32(px + 0.5), 0, 0, 0, weight, 0, 0, 0, win.DEFAULT_CHARSET,
			win.OUT_TT_PRECIS, win.CLIP_DEFAULT_PRECIS, win.ANTIALIASED_QUALITY, win.DEFAULT_PITCH, face)
		if h == nil do continue
		win.SelectObject(g_glyph_dc, win.HGDIOBJ(h))
		// GDI silently substitutes missing faces; keep this one only if it's what we asked for.
		got: [64]u16
		n := GetTextFaceW(g_glyph_dc, len(got), &got[0])
		if i < len(faces) - 1 && !wstr_eq(got[:max(n - 1, 0)], face) {
			win.DeleteObject(win.HGDIOBJ(h))
			continue
		}
		tm: win.TEXTMETRICW
		win.GetTextMetricsW(g_glyph_dc, &tm)
		f.impl.hfont = h
		f.ascent  = f32(tm.tmAscent)
		f.descent = f32(tm.tmDescent)
		return true
	}
	return false
}

font_destroy :: proc(f: ^Font) {
	if f.impl.hfont != nil do win.DeleteObject(win.HGDIOBJ(f.impl.hfont))
	f.impl.hfont = nil
}

@(private)
font_raster :: proc(f: ^Font, cp: rune, out: []u8, stride: i32) -> (r: Raster, ok: bool) {
	if f.impl.hfont == nil || cp > 0xFFFF do return {}, false
	win.SelectObject(g_glyph_dc, win.HGDIOBJ(f.impl.hfont))
	mat := MAT2{eM11 = {0, 1}, eM22 = {0, 1}}
	gm: GLYPHMETRICS
	size := GetGlyphOutlineW(g_glyph_dc, u32(cp), GGO_GRAY8_BITMAP, &gm, 0, nil, &mat)
	if size == GDI_ERROR do return {}, false
	r.adv = f32(gm.gmCellIncX)
	if size == 0 do return r, true // blank glyph (space)

	pitch := i32((gm.gmBlackBoxX + 3) & ~u32(3)) // DWORD-aligned rows
	w, h := i32(gm.gmBlackBoxX), i32(gm.gmBlackBoxY)
	buf: [SCRATCH * SCRATCH]u8
	if w > stride || h > stride || int(size) > len(buf) do return r, true // absurdly large: draw nothing
	if GetGlyphOutlineW(g_glyph_dc, u32(cp), GGO_GRAY8_BITMAP, &gm, size, &buf[0], &mat) == GDI_ERROR do return {}, false

	for y in 0 ..< h {
		for x in 0 ..< w {
			v := u32(buf[y * pitch + x]) // 0..64
			out[y * stride + x] = u8(min(v * 255 / 64, 255))
		}
	}
	r.w, r.h = w, h
	r.ox = gm.gmptGlyphOrigin.x
	r.oy = -gm.gmptGlyphOrigin.y // origin is the top-left relative to the baseline, y up
	return r, true
}

@(private)
wstr_eq :: proc(a: []u16, b: win.wstring) -> bool {
	p := ([^]u16)(rawptr(b))
	for ch, i in a do if p[i] != ch do return false
	return p[len(a)] == 0
}
