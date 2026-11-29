package tests

import "core:testing"

import "../config"
import "../dsp"
import "../shared"

@(private = "file")
ramp :: proc(buf: []f32, start: int) {
	for &s, i in buf do s = f32(start + i)
}

@(private = "file")
is_ramp :: proc(buf: []f32, start: int) -> bool {
	for s, i in buf do if s != f32(start + i) do return false
	return true
}

@(private = "file")
is_silent :: proc(buf: []f32) -> bool {
	for s in buf do if s != 0 do return false
	return true
}

@(test)
ring_primes_then_plays_in_order :: proc(t: ^testing.T) {
	r := new(shared.Audio_Ring); defer free(r)
	testing.expect(t, !shared.ring_active(r), "inactive until opened")
	shared.ring_open(r, 100)
	testing.expect(t, shared.ring_active(r))

	src: [128]f32
	out: [64]f32
	ramp(src[:50], 1)
	shared.ring_write(r, src[:50])
	for &s in out do s = 9
	testing.expect(t, shared.ring_read(r, out[:]) == 0, "waits for the target fill")
	testing.expect(t, is_silent(out[:]), "silence while priming")

	ramp(src[:60], 51)
	shared.ring_write(r, src[:60])
	testing.expect(t, shared.ring_read(r, out[:]) == 64)
	testing.expect(t, is_ramp(out[:], 1), "plays from the oldest queued frame")
	shared.ring_close(r)
	testing.expect(t, !shared.ring_active(r))
}

@(test)
ring_underrun_pads_and_reprimes :: proc(t: ^testing.T) {
	r := new(shared.Audio_Ring); defer free(r)
	shared.ring_open(r, 100)
	src: [128]f32
	out: [64]f32
	ramp(src[:110], 1)
	shared.ring_write(r, src[:110])
	shared.ring_read(r, out[:]) // 46 left

	testing.expect(t, shared.ring_read(r, out[:]) == 46, "plays what's left")
	testing.expect(t, is_ramp(out[:46], 65))
	testing.expect(t, is_silent(out[46:]), "pads the rest with silence")

	ramp(src[:50], 111)
	shared.ring_write(r, src[:50])
	testing.expect(t, shared.ring_read(r, out[:]) == 0, "after an underrun it waits for the target again")
	ramp(src[:60], 161)
	shared.ring_write(r, src[:60])
	testing.expect(t, shared.ring_read(r, out[:]) == 64)
	testing.expect(t, is_ramp(out[:], 111), "nothing written was lost")
}

@(test)
ring_overrun_drops_oldest :: proc(t: ^testing.T) {
	r := new(shared.Audio_Ring); defer free(r)
	shared.ring_open(r, 100)
	src: [300]f32
	out: [10]f32
	ramp(src[:], 0)
	shared.ring_write(r, src[:])
	testing.expect(t, shared.ring_read(r, out[:]) == 10)
	testing.expect(t, is_ramp(out[:], 200), "skipped back to target frames behind the newest")
	testing.expect(t, r.write - r.read == 90)
}

@(test)
ring_full_drops_newest_on_write :: proc(t: ^testing.T) {
	r := new(shared.Audio_Ring); defer free(r)
	shared.ring_open(r, 100)
	big := make([]f32, shared.RING_FRAMES + 10); defer delete(big)
	testing.expect(t, shared.ring_write(r, big) == shared.RING_FRAMES)
	testing.expect(t, shared.ring_write(r, big[:1]) == 0, "full")
}

@(test)
ring_counters_wrap :: proc(t: ^testing.T) {
	r := new(shared.Audio_Ring); defer free(r)
	// Starts 10 frames before both the u32 counters and the buffer index wrap.
	r.write = max(u32) - 9
	shared.ring_open(r, 16)
	testing.expect(t, r.read == r.write)
	src: [30]f32
	out: [30]f32
	ramp(src[:], 7)
	testing.expect(t, shared.ring_write(r, src[:]) == 30)
	testing.expect(t, r.write == 20)
	testing.expect(t, shared.ring_read(r, out[:]) == 30)
	testing.expect(t, is_ramp(out[:], 7))
}

@(test)
ring_open_drops_stale :: proc(t: ^testing.T) {
	r := new(shared.Audio_Ring); defer free(r)
	src: [200]f32
	shared.ring_open(r, 50)
	shared.ring_write(r, src[:])
	shared.ring_close(r)
	shared.ring_open(r, 50)
	testing.expect(t, r.write - r.read == 0, "audio from before the monitor restarted is never played")
}

@(test)
config_monitor_round_trip :: proc(t: ^testing.T) {
	a := config.config_default()
	testing.expect(t, !a.monitor.on, "monitoring defaults to off")
	testing.expect(t, a.monitor.volume_db == dsp.MONITOR_DB_DEFAULT)
	a.monitor.on = true
	a.monitor.volume_db = -12.5
	config.name_set(&a.monitor.device, "Headphones (Arctis 7 \"Game\")")

	buf: [config.MAX_FILE]u8
	n := config.config_format(&a, buf[:])
	testing.expect(t, n > 0)
	b := config.config_default()
	config.config_parse(string(buf[:n]), &b)
	testing.expectf(t, a == b, "round trip mismatch:\n%s", string(buf[:n]))
}

@(test)
config_monitor_sanitize :: proc(t: ^testing.T) {
	c := config.config_default()
	config.config_parse("[monitor]\non = true\nvolume_db = 100\ndevice = \"Speakers\"\n", &c)
	testing.expect(t, c.monitor.on)
	testing.expect(t, c.monitor.volume_db == dsp.MONITOR_DB_MAX)
	testing.expect(t, config.name_string(&c.monitor.device) == "Speakers")

	config.config_parse("monitor.volume_db = -1000\n", &c)
	testing.expect(t, c.monitor.volume_db == dsp.MONITOR_DB_MIN)
	config.config_parse("[monitor]\nvolume_db = nan\n", &c)
	testing.expect(t, c.monitor.volume_db == dsp.MONITOR_DB_DEFAULT)
}
