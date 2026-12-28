package tests

import "core:testing"
import "core:time"
import "../audio"

// VB-Cable outputs are voz's own output; they must never show up as a mic.
@(test)
cable_output_filter :: proc(t: ^testing.T) {
	testing.expect(t, audio.is_cable_output("CABLE Output (VB-Audio Virtual Cable)"))
	testing.expect(t, audio.is_cable_output("CABLE-A Output (VB-Audio Cable A)"))
	testing.expect(t, !audio.is_cable_output("CABLE Input (VB-Audio Virtual Cable)"))
	testing.expect(t, !audio.is_cable_output("Microphone (Scarlett Solo USB)"))
	testing.expect(t, !audio.is_cable_output("CABLE"))
	testing.expect(t, !audio.is_cable_output(""))

	// Input is the side voz writes to.
	testing.expect(t, audio.is_cable_input("CABLE Input (VB-Audio Virtual Cable)"))
	testing.expect(t, audio.is_cable_input("CABLE-B Input (VB-Audio Cable B)"))
	testing.expect(t, !audio.is_cable_input("CABLE Output (VB-Audio Virtual Cable)"))
	testing.expect(t, !audio.is_cable_input("Speakers (Realtek Audio)"))
}

// Once re-enabled, suppression gets as many slow callbacks as it did the first time.
@(test)
overload_guard_starts_over_after_suspending :: proc(t: ^testing.T) {
	e := new(audio.Engine)
	defer free(e)
	e.cycle_budget = 1 // cycles per frame
	for round in 1 ..= 2 {
		e.chain.ns_run, e.chain.ns_suspended = true, false
		for block in 1 ..= audio.OVERLOAD_BLOCKS {
			audio.overload_guard(e, 1000, 480)
			testing.expectf(t, e.chain.ns_suspended == (block == audio.OVERLOAD_BLOCKS), "round %d, slow callback %d", round, block)
		}
	}
}

// The overload guard's cycle counter rate, measured over about 2 ms, must be the rate that
// 100 ms gives.
@(test)
tsc_rate_from_two_readings :: proc(t: ^testing.T) {
	if !time.has_invariant_tsc() do return
	e := new(audio.Engine)
	defer free(e)
	audio.tsc_mark(e)
	audio.tsc_measure(e)
	from := audio.tsc_read()
	time.sleep(100 * time.Millisecond)
	to := audio.tsc_read()
	slept := f64(to.cycles - from.cycles) / time.duration_seconds(time.tick_diff(from.tick, to.tick))
	off := abs(f64(e.tsc_hz) - slept) / slept
	testing.expectf(t, off < 0.01, "2 ms gave %d Hz, 100 ms gave %.0f Hz", e.tsc_hz, slept)
}
