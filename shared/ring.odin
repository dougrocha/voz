package shared

import "core:sync"

// Audio_Ring: lock-free single-producer/single-consumer f32 ring between two audio devices
// with independent clocks (voz's duplex device writes, the monitor device reads).
// Positions are free-running u32 counters; fill = write - read, wrap-safe because the
// capacity is far below 2^31. Glitch-tolerant rather than sample-exact:
// - the reader waits (silence) until `target` frames are queued, then plays;
// - on underrun it plays what it has, pads with silence and waits for `target` again;
// - when the fill drifts above 2 * target it skips the oldest frames back down to `target`;
// - a full ring drops the newest frames on write (only when the reader has stalled).

RING_FRAMES :: 16384 // ~340 ms at 48 kHz
#assert(RING_FRAMES & (RING_FRAMES - 1) == 0)
@(private) RING_MASK :: RING_FRAMES - 1

Audio_Ring :: struct {
	buf:    [RING_FRAMES]f32,
	write:  u32,  // atomic; advanced only by the producer
	read:   u32,  // atomic; advanced only by the consumer
	active: bool, // atomic; the producer writes only while set
	target: u32,  // consumer side; set by ring_open before the consumer starts
	primed: bool, // consumer only
}

// Producer. Returns the frames written; fewer than len(src) only when the ring is full.
ring_write :: proc "contextless" (r: ^Audio_Ring, src: []f32) -> int {
	w := sync.atomic_load_explicit(&r.write, .Relaxed)
	rd := sync.atomic_load_explicit(&r.read, .Acquire)
	n := min(len(src), RING_FRAMES - int(w - rd))
	if n <= 0 do return 0
	i := int(w & RING_MASK)
	first := min(n, RING_FRAMES - i)
	copy(r.buf[i:i + first], src[:first])
	copy(r.buf[:n - first], src[first:n])
	sync.atomic_store_explicit(&r.write, w + u32(n), .Release)
	return n
}

// Consumer. Always fills dst (silence where there's nothing to play). Returns the frames
// taken from the ring.
ring_read :: proc "contextless" (r: ^Audio_Ring, dst: []f32) -> int {
	w := sync.atomic_load_explicit(&r.write, .Acquire)
	rd := sync.atomic_load_explicit(&r.read, .Relaxed)
	fill := w - rd
	if !r.primed {
		if fill < r.target {
			for &s in dst do s = 0
			return 0
		}
		r.primed = true
	}
	if fill > 2 * r.target {
		rd = w - r.target
		fill = r.target
	}
	n := min(len(dst), int(fill))
	i := int(rd & RING_MASK)
	first := min(n, RING_FRAMES - i)
	copy(dst[:first], r.buf[i:i + first])
	copy(dst[first:n], r.buf[:n - first])
	for &s in dst[n:] do s = 0
	if n < len(dst) do r.primed = false
	sync.atomic_store_explicit(&r.read, rd + u32(n), .Release)
	return n
}

// Producer-visible switch.
ring_active :: #force_inline proc "contextless" (r: ^Audio_Ring) -> bool {
	return sync.atomic_load_explicit(&r.active, .Acquire)
}

// Call while the consumer isn't running: drops anything stale, sets the fill to wait for,
// and lets the producer write. The consumer device's start publishes these writes.
ring_open :: proc "contextless" (r: ^Audio_Ring, target: u32) {
	sync.atomic_store_explicit(&r.read, sync.atomic_load_explicit(&r.write, .Acquire), .Release)
	r.target = clamp(target, 1, RING_FRAMES / 4)
	r.primed = false
	sync.atomic_store_explicit(&r.active, true, .Release)
}

ring_close :: proc "contextless" (r: ^Audio_Ring) {
	sync.atomic_store_explicit(&r.active, false, .Release)
}
