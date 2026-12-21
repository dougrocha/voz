# Sound

voz cleans the microphone and sends it to VB-Cable. Hear yourself plays the same on a second output.

## Sub-features

- `chain`: high-pass, noise suppression, gate, EQ, compressor, limiter.
- `mute`: silence from the first moment.
- `monitor`: Hear yourself, a little late, without gaps.

## How to get to it (user POV)

- Pick CABLE Output as the microphone in a call. Turn on Hear yourself on the Main page.

## Driving it with voz.py

Preconditions: none.

- **What can be checked without listening.** `python .claude/skills/verify-voz/voz.py prove audio`. It runs the tests, which put known sound through the real chain.
- **Speed.** `odin run tools/build -- bench`, before and after a change to `dsp`.

## Gotchas

- No sound is recorded or played here. When a change could be heard, say that nobody has listened to it, and ask the user to.
- The buffer between the two outputs is tested on one thread, so those tests can't find a race.
