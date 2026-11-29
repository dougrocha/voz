package ui

// Dirty-rect rendering. With a Recorder on the canvas, a frame's shapes and text are listed
// instead of drawn. canvas_end compares the list with the one the canvas already shows and
// redraws only the pixels where they differ: nothing when a frame changed nothing, a few
// meter segments on a meter tick, one control on a hover.
//
// The result is the same canvas a full redraw gives. A pixel outside the redrawn region is
// covered by the same commands in the same order in both lists, so it already holds the right
// value; inside the region every command is drawn again, in order, clipped to it.
// Fixed size, no allocation. A frame with more commands than fit is drawn directly instead.

CMD_CAP  :: 4096
TEXT_CAP :: 16384

@(private) Cmd_Kind :: enum u8 { Fill, Stroke, Shadow, Line, Text }

@(private)
Cmd :: struct {
	kind:   Cmd_Kind,
	col:    Color,
	r:      Rect,  // Line: ax, ay, bx, by. Text: x and the baseline y in r.x, r.y.
	p0, p1: f32,   // Fill: radius. Stroke: radius, width. Shadow: radius, blur. Line: width. Text: font px.
	font:   ^Font,
	text:   i32,   // offset and length in the list's text bytes
	len:    i32,
	bounds: Clip,  // every pixel the command can touch, unclipped
}

@(private)
Cmd_List :: struct {
	n:      int,
	text_n: int,
	cmds:   [CMD_CAP]Cmd,
	text:   [TEXT_CAP]u8,
}

Recorder :: struct {
	lists:   [2]Cmd_List,
	cur:     int,  // the list being recorded; the other is what the canvas shows
	shown:   bool, // the canvas holds exactly lists[1 - cur]
	on:      bool, // between canvas_begin and canvas_end, and not spilled
	spilled: bool, // this frame outgrew the list and was drawn directly
	gc:      ^Glyph_Cache,
	limit:   int,  // commands per frame before spilling; 0 = CMD_CAP (tests lower it)
}

// The canvas no longer shows the last recorded frame (new pixels, new size, new fonts):
// the next frame is drawn in full.
recorder_invalidate :: proc "contextless" (rec: ^Recorder) {
	rec.shown = false
}

@(private)
recording :: #force_inline proc "contextless" (c: ^Canvas) -> bool {
	return c.rec != nil && c.rec.on
}

// Starts a frame. Without a recorder this only resets the clip and shapes draw as they come.
canvas_begin :: proc "contextless" (c: ^Canvas) {
	canvas_full_clip(c)
	rec := c.rec
	if rec == nil do return
	l := &rec.lists[rec.cur]
	l.n, l.text_n = 0, 0
	rec.on, rec.spilled = true, false
}

DIRTY_MAX :: 8

// The pixels a frame repainted: up to DIRTY_MAX rects, none touching another.
Dirty :: struct {
	n:     int,
	rects: [DIRTY_MAX]Clip,
}

@(private) DIRTY_JOIN :: 8 // rects closer than this are repainted as one

// Adds a rect to the set. Rects that overlap must become one (a pixel repainted twice would take a
// translucent shape twice), and near neighbours are joined to keep the set small.
@(private)
dirty_add :: proc "contextless" (d: ^Dirty, add: Clip, w, h: i32) {
	b := Clip{max(add.x0, 0), max(add.y0, 0), min(add.x1, w), min(add.y1, h)}
	if b.x0 >= b.x1 || b.y0 >= b.y1 do return
	for i := 0; i < d.n; {
		r := d.rects[i]
		apart := b.x0 >= r.x1 + DIRTY_JOIN || r.x0 >= b.x1 + DIRTY_JOIN || b.y0 >= r.y1 + DIRTY_JOIN || r.y0 >= b.y1 + DIRTY_JOIN
		// Full: fold the first rect in whether it is near or not.
		if apart && !(d.n == DIRTY_MAX && i == 0) {
			i += 1
			continue
		}
		b = {min(b.x0, r.x0), min(b.y0, r.y0), max(b.x1, r.x1), max(b.y1, r.y1)}
		d.n -= 1
		d.rects[i] = d.rects[d.n]
		i = 0 // b grew: it may reach rects already passed
	}
	d.rects[d.n] = b
	d.n += 1
}

@(private) ALIGN_LOOK :: 32 // how far to look for the other list's next command when the two fall out of step
@(private) ALIGN_GIVE_UP :: 64 // this many commands with no partner: it is a different page, repaint the rest

// Ends a frame: brings the canvas up to date and returns what was repainted (n = 0 when the
// frame changed nothing). The clip is left full.
canvas_end :: proc "contextless" (c: ^Canvas) -> (dirty: Dirty) {
	full := Clip{0, 0, c.w, c.h}
	rec := c.rec
	if rec == nil do return {1, {0 = full}}
	rec.on = false
	if rec.spilled {
		rec.spilled, rec.shown = false, false
		return {1, {0 = full}}
	}

	new, old := &rec.lists[rec.cur], &rec.lists[1 - rec.cur]
	if !rec.shown {
		dirty = {1, {0 = full}}
	} else {
		// Pair the old list's commands with the new one's, in order. A command with no partner
		// has changed, appeared or gone, and the pixels it can touch are repainted. Any pairing
		// of equal commands that keeps their order is sound; a better one just repaints less.
		oe, ne := old.n, new.n
		for oe > 0 && ne > 0 && cmd_same(old, new, oe - 1, ne - 1) {
			oe -= 1
			ne -= 1
		}
		i, j, lost := 0, 0, 0
		for i < oe && j < ne && lost < ALIGN_GIVE_UP {
			if cmd_same(old, new, i, j) {
				i += 1
				j += 1
				continue
			}
			// Usually one command changed (a colour, a position) and the next pair matches again.
			// If not, commands were added or removed here: look ahead for where the lists meet.
			if !(i + 1 < oe && j + 1 < ne && cmd_same(old, new, i + 1, j + 1)) {
				met := false
				for k in 1 ..= ALIGN_LOOK {
					if i + k < oe && cmd_same(old, new, i + k, j) {
						for t in 0 ..< k do dirty_add(&dirty, old.cmds[i + t].bounds, c.w, c.h)
						i += k
						met = true
						break
					}
					if j + k < ne && cmd_same(old, new, i, j + k) {
						for t in 0 ..< k do dirty_add(&dirty, new.cmds[j + t].bounds, c.w, c.h)
						j += k
						met = true
						break
					}
				}
				if met do continue
				lost += 1
			}
			dirty_add(&dirty, old.cmds[i].bounds, c.w, c.h)
			dirty_add(&dirty, new.cmds[j].bounds, c.w, c.h)
			i += 1
			j += 1
		}
		for ; i < oe; i += 1 do dirty_add(&dirty, old.cmds[i].bounds, c.w, c.h)
		for ; j < ne; j += 1 do dirty_add(&dirty, new.cmds[j].bounds, c.w, c.h)
	}

	// Where the background doesn't fully cover a pixel (the last row or column at a fractional
	// scale), a redraw blends over what was there, so the pixel depends on how often it was
	// drawn. Full redraws settle it within a few frames; here it is settled at once.
	cover := opaque_cover(new)
	for r in dirty.rects[:dirty.n] {
		c.clip = r
		replay(c, new)
		settle(c, new, {r.x0, r.y0, min(r.x1, cover.x0), r.y1})
		settle(c, new, {max(r.x0, cover.x1), r.y0, r.x1, r.y1})
		settle(c, new, {max(r.x0, cover.x0), r.y0, min(r.x1, cover.x1), min(r.y1, cover.y0)})
		settle(c, new, {max(r.x0, cover.x0), max(r.y0, cover.y1), min(r.x1, cover.x1), r.y1})
	}
	c.clip = full
	rec.cur = 1 - rec.cur
	rec.shown = true
	return
}


// The pixels the frame's first command overwrites outright, if it is an opaque square-cornered
// fill (the window background). Everything drawn there starts from a known colour.
@(private)
opaque_cover :: proc "contextless" (l: ^Cmd_List) -> Clip {
	if l.n == 0 do return {}
	b := &l.cmds[0]
	if b.kind != .Fill || u32(b.col) >> 24 != 255 || b.p0 > 0 do return {}
	return {iceil(b.r.x), iceil(b.r.y), ifloor(b.r.x + b.r.w), ifloor(b.r.y + b.r.h)}
}

// Redraws the region until it stops changing. A no-op for an empty region.
@(private)
settle :: proc "contextless" (c: ^Canvas, l: ^Cmd_List, region: Clip) {
	if region.x0 >= region.x1 || region.y0 >= region.y1 do return
	CHUNK :: 4096
	before: [CHUNK]u32
	w := region.x1 - region.x0
	// Narrow strips in practice; anything wider than the buffer is taken a piece at a time.
	if w > CHUNK {
		settle(c, l, {region.x0, region.y0, region.x0 + CHUNK, region.y1})
		settle(c, l, {region.x0 + CHUNK, region.y0, region.x1, region.y1})
		return
	}
	rows := max(CHUNK / w, 1)
	for y0 := region.y0; y0 < region.y1; y0 += rows {
		y1 := min(y0 + rows, region.y1)
		c.clip = {region.x0, y0, region.x1, y1}
		for _ in 0 ..< 32 {
			n := 0
			for y in y0 ..< y1 {
				copy(before[n:][:w], c.px[y * c.w + region.x0:][:w])
				n += int(w)
			}
			replay(c, l)
			n = 0
			same := true
			for y in y0 ..< y1 {
				row := c.px[y * c.w + region.x0:]
				for x in 0 ..< int(w) do same &&= before[n + x] == row[x]
				n += int(w)
			}
			if same do break
		}
	}
}

@(private)
cmd_same :: proc "contextless" (la, lb: ^Cmd_List, i, j: int) -> bool {
	a, b := &la.cmds[i], &lb.cmds[j]
	if a.kind != b.kind || a.col != b.col || a.r != b.r || a.p0 != b.p0 || a.p1 != b.p1 do return false
	if a.kind != .Text do return true
	if a.font != b.font || a.len != b.len do return false
	return string(la.text[a.text:][:a.len]) == string(lb.text[b.text:][:b.len])
}

// Draws the list's commands that reach into the canvas clip. Recording must be off.
@(private)
replay :: proc "contextless" (c: ^Canvas, l: ^Cmd_List) {
	clip := c.clip
	for &cmd in l.cmds[:l.n] {
		b := cmd.bounds
		if b.x0 >= clip.x1 || b.x1 <= clip.x0 || b.y0 >= clip.y1 || b.y1 <= clip.y0 do continue
		switch cmd.kind {
		case .Fill:   fill_rrect(c, cmd.r, cmd.p0, cmd.col)
		case .Stroke: stroke_rrect(c, cmd.r, cmd.p0, cmd.p1, cmd.col)
		case .Shadow: fill_shadow(c, cmd.r, cmd.p0, cmd.p1, cmd.col)
		case .Line:   stroke_line(c, cmd.r.x, cmd.r.y, cmd.r.w, cmd.r.h, cmd.p0, cmd.col)
		case .Text:   draw_text(c, c.rec.gc, cmd.font, cmd.r.x, cmd.r.y, string(l.text[cmd.text:][:cmd.len]), cmd.col)
		}
	}
}

// The list is full: draw what was recorded, and let the rest of the frame draw directly.
@(private)
spill :: proc "contextless" (c: ^Canvas) {
	rec := c.rec
	rec.on, rec.spilled = false, true
	replay(c, &rec.lists[rec.cur])
}

// Returns false when the frame spilled; the caller then draws the shape itself.
@(private)
record_shape :: proc "contextless" (c: ^Canvas, kind: Cmd_Kind, r: Rect, p0, p1: f32, col: Color, b: Clip) -> bool {
	rec := c.rec
	l := &rec.lists[rec.cur]
	if l.n >= (rec.limit > 0 ? min(rec.limit, CMD_CAP) : CMD_CAP) {
		spill(c)
		return false
	}
	l.cmds[l.n] = {kind = kind, col = col, r = r, p0 = p0, p1 = p1, bounds = b}
	l.n += 1
	return true
}

// As record_shape, for draw_text. pen is what draw_text returns.
@(private)
record_text :: proc "contextless" (c: ^Canvas, gc: ^Glyph_Cache, f: ^Font, x, y: f32, s: string, col: Color) -> (pen: f32, ok: bool) {
	rec := c.rec
	rec.gc = gc
	l := &rec.lists[rec.cur]
	if l.text_n + len(s) > TEXT_CAP {
		spill(c)
		return 0, false
	}
	b: Clip
	b, pen = text_bounds(gc, f, x, y, s)
	if !record_shape(c, .Text, {x, y, 0, 0}, f.px, 0, col, b) do return 0, false
	cmd := &l.cmds[l.n - 1]
	cmd.font, cmd.text, cmd.len = f, i32(l.text_n), i32(len(s))
	copy(l.text[l.text_n:], s)
	l.text_n += len(s)
	return pen, true
}
