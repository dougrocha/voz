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
}

// The overload guard's cycle counter rate, measured from two readings instead of a sleep,
// must be the rate the sleeping measurement gives.
@(test)
tsc_rate_from_two_readings :: proc(t: ^testing.T) {
	if !time.has_invariant_tsc() do return
	e := new(audio.Engine)
	defer free(e)
	audio.tsc_mark(e)
	audio.tsc_measure(e)
	slept, ok := time.tsc_frequency(100 * time.Millisecond)
	if !ok do return
	off := abs(f64(e.tsc_hz) - f64(slept)) / f64(slept)
	testing.expectf(t, off < 0.01, "two readings gave %d Hz, sleeping gave %d Hz", e.tsc_hz, slept)
}

@(test)
cable_input_match :: proc(t: ^testing.T) {
	testing.expect(t, audio.is_cable_input("CABLE Input (VB-Audio Virtual Cable)"))
	testing.expect(t, audio.is_cable_input("CABLE-B Input (VB-Audio Cable B)"))
	testing.expect(t, !audio.is_cable_input("CABLE Output (VB-Audio Virtual Cable)"))
	testing.expect(t, !audio.is_cable_input("Speakers (Realtek Audio)"))
}
