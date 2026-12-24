---
name: verify-voz
description: Drive the real voz (its window, tray behaviour, sound settings, shortcuts and config file) on a hidden desktop with throwaway settings, and keep proof. Use to show that a voz change works in the real app rather than only in tests, to reproduce a bug, or to take before and after pictures for a pull request. Windows only.
---

# Verify voz

One script does it all, from the repo root: `python .claude/skills/verify-voz/voz.py`. Without arguments it lists its commands. `prove all` takes about a minute. Look at the pictures it kept, not only at its `FAIL` lines.

`prove` shows that the app works. `just check` runs the tests and decides whether a change is ready; it never starts voz.

## Safety

- Never start voz except through the script. On the user's desktop, or without `VOZ_CONFIG_DIR`, it changes their settings.
- Keep push to talk bound in every `config` you write, as `SAFE_CONFIG` does. Without it the live microphone goes to VB-Cable, and into any call that listens.
- Never drive a release build: it removes the user's Start with Windows entry. `odin run tools/build -- release` also replaces their `voz.exe`.
- If the user's voz is running, ask them to quit it.

## What counts as proof

- For something no feature covers, add a check to its `prove_` function. When a feature changes on purpose, change its check in the same commit, and see it fail on the old behaviour.
- A drag lasts one frame, because Windows sees that the real pointer is elsewhere. That is enough for a slider, not for an EQ point: use the arrow keys.
- Nobody listens here. When a change could be heard, ask the user to. After a change to `dsp`, compare `odin run tools/build -- bench` before and after.
- Not covered, so say so: a device being unplugged, picking devices, the tray menu, a shortcut pressed in another app, coming to the front, and Start with Windows.

## Pictures

Only when a pull request needs a before and after for a visible change. Never commit them.

1. On the unchanged code: `pictures before`. With the change: `pictures after`, which writes what differs to `build/shots/changed`.
2. Look at every picture there and tell the user what you saw.
3. Attach the ones that show the change: `gh pr create ... --attach 'build/shots/changed/NAME.png#Before and after: settings page'`.
