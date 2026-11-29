package dsp

import "base:intrinsics"
import "core:simd"

// Four-wide block helpers. Each gives the same bits as the one-sample-at-a-time loop it replaces:
// tests/dsp_ref_test.odin holds those loops and compares. A chunk with a NaN in it ends the wide
// part and the plain loop finishes the block, since max and clamp treat NaN by operand order.

@(private) V4 :: #simd[4]f32
@(private) M4 :: #simd[4]u32

@(private)
load4 :: #force_inline proc "contextless" (p: ^f32) -> V4 {
	return intrinsics.unaligned_load((^V4)(p))
}

@(private)
store4 :: #force_inline proc "contextless" (p: ^f32, v: V4) {
	intrinsics.unaligned_store((^V4)(p), v)
}

@(private)
has_nan :: #force_inline proc "contextless" (v: V4) -> bool {
	return simd.reduce_or(simd.lanes_ne(v, v)) != 0
}

// max |s| over the block.
@(private)
block_peak :: proc "contextless" (block: []f32) -> f32 {
	i := 0
	acc: V4
	for ; i + 4 <= len(block); i += 4 {
		v := load4(&block[i])
		if has_nan(v) do break
		acc = simd.max(acc, simd.abs(v))
	}
	p := simd.reduce_max(acc)
	for ; i < len(block); i += 1 do p = max(p, abs(block[i]))
	return p
}

// s *= g over the block; returns the peak of the result.
@(private)
gain_peak :: proc "contextless" (block: []f32, g: f32) -> f32 {
	i := 0
	acc: V4
	gv := V4(g)
	for ; i + 4 <= len(block); i += 4 {
		v := load4(&block[i]) * gv
		if has_nan(v) do break
		store4(&block[i], v)
		acc = simd.max(acc, simd.abs(v))
	}
	p := simd.reduce_max(acc)
	for ; i < len(block); i += 1 {
		block[i] *= g
		p = max(p, abs(block[i]))
	}
	return p
}

// s = clamp(s, -1, 1) over the block; returns the peak of the result.
@(private)
clamp_peak :: proc "contextless" (block: []f32) -> f32 {
	i := 0
	acc: V4
	for ; i + 4 <= len(block); i += 4 {
		v := load4(&block[i])
		if has_nan(v) do break
		v = simd.clamp(v, V4(-1), V4(1))
		store4(&block[i], v)
		acc = simd.max(acc, simd.abs(v))
	}
	p := simd.reduce_max(acc)
	for ; i < len(block); i += 1 {
		block[i] = clamp(block[i], -1, 1)
		p = max(p, abs(block[i]))
	}
	return p
}

// True if any |s| > limit.
@(private)
any_above :: proc "contextless" (block: []f32, limit: f32) -> bool {
	i := 0
	hit: M4
	lv := V4(limit)
	for ; i + 4 <= len(block); i += 4 {
		hit = simd.bit_or(hit, simd.lanes_gt(simd.abs(load4(&block[i])), lv))
	}
	if simd.reduce_or(hit) != 0 do return true
	for ; i < len(block); i += 1 do if abs(block[i]) > limit do return true
	return false
}

@(private)
scale :: #force_inline proc "contextless" (block: []f32, g: f32) {
	for &s in block do s *= g
}

@(private, rodata) EQ_HEAD := [3]M4{{~u32(0), 0, 0, 0}, {~u32(0), ~u32(0), 0, 0}, {~u32(0), ~u32(0), ~u32(0), 0}}
@(private, rodata) EQ_TAIL := [3]M4{{0, ~u32(0), ~u32(0), ~u32(0)}, {0, 0, ~u32(0), ~u32(0)}, {0, 0, 0, ~u32(0)}}

// The enabled EQ bands in series, one band per lane: at step i lane k filters sample i - k, taking
// its input from lane k - 1's output of the step before. Every band does exactly biquad_block's
// arithmetic on exactly its samples, but the bands' dependency chains overlap instead of queueing.
// The first and last steps mask off the lanes whose sample is outside the block.
@(private)
eq_block :: proc "contextless" (ch: ^Chain, block: []f32) {
	n := ch.eq_count
	N := len(block)
	if n < 2 || N < 8 {
		for i in 0 ..< n do biquad_block(&ch.eq[ch.eq_active[i]], block)
		return
	}

	b0a, b1a, b2a, a1a, a2a, z1a, z2a: [4]f32
	for k in 0 ..< n {
		f := &ch.eq[ch.eq_active[k]]
		b0a[k], b1a[k], b2a[k], a1a[k], a2a[k], z1a[k], z2a[k] = f.b0, f.b1, f.b2, f.a1, f.a2, f.z1, f.z2
	}
	b0, b1, b2 := simd.from_array(b0a), simd.from_array(b1a), simd.from_array(b2a)
	a1, a2     := simd.from_array(a1a), simd.from_array(a2a)
	z1, z2     := simd.from_array(z1a), simd.from_array(z2a)
	y: V4
	last := n - 1

	for i in 0 ..< last {
		x := simd.shuffle(y, V4(block[i]), 4, 0, 1, 2)
		y = b0 * x + z1
		m := EQ_HEAD[i]
		z1 = simd.select(m, b1 * x - a1 * y + z2, z1)
		z2 = simd.select(m, b2 * x - a2 * y, z2)
	}
	for i in last ..< N {
		x := simd.shuffle(y, V4(block[i]), 4, 0, 1, 2)
		y = b0 * x + z1
		z1 = b1 * x - a1 * y + z2
		z2 = b2 * x - a2 * y
		ya := simd.to_array(y)
		block[i - last] = ya[last]
	}
	for t in 0 ..< last {
		x := simd.shuffle(y, V4(0), 4, 0, 1, 2)
		y = b0 * x + z1
		m := EQ_TAIL[t]
		z1 = simd.select(m, b1 * x - a1 * y + z2, z1)
		z2 = simd.select(m, b2 * x - a2 * y, z2)
		ya := simd.to_array(y)
		block[N - last + t] = ya[last]
	}

	z1a, z2a = simd.to_array(z1), simd.to_array(z2)
	for k in 0 ..< n {
		f := &ch.eq[ch.eq_active[k]]
		f.z1 = abs(z1a[k]) < DENORMAL_EPS ? 0 : z1a[k]
		f.z2 = abs(z2a[k]) < DENORMAL_EPS ? 0 : z2a[k]
	}
}
