---
name: verify-voz
description: Drive the real voz (its window, tray behaviour, sound settings, shortcuts and voz.toml) on a hidden desktop with throwaway settings, and keep proof. Use to show that a voz change works in the real app rather than only in tests, to reproduce a bug, or to take before and after pictures for a pull request. Windows only.
---

# Verify voz

Run everything from the repo root through one script, `python .claude/skills/verify-voz/voz.py`.

```sh
python .claude/skills/verify-voz/voz.py doctor             # is this PC ready? changes nothing
python .claude/skills/verify-voz/voz.py prove settings     # build, drive the feature, check it, clean up
python .claude/skills/verify-voz/voz.py prove all          # every feature, in about a minute
```

Pick the feature from [features/README.md](features/README.md). `prove` exits 0 only when every check held. Read its `FAIL` lines, and look at the pictures it kept.

`prove` builds first, starts voz on a desktop that nobody sees with its own settings folder, clicks in its window, and reads the result from the window and from `voz.toml`. It ends only the voz it started.

`just check` runs the tests and decides whether a change is ready (AGENTS.md). It doesn't start voz, so it proves nothing about the window, the tray or the saved file.

For something no feature covers, add a check to the feature's `prove_` function in `voz.py`: `click`, `drag`, `key`, `shot` and `saves` are there for it. Spots to click are in `AT`; a click that misses fails the check after it.

## Rules

- Only one voz runs at a time. If the user's is running, the script stops and says so: ask them to quit it, never stop it yourself.
- Never start voz on the user's desktop.
- Keep push to talk bound in the settings a drive uses, as `SAFE_CONFIG` does. Without it the live microphone goes to VB-Cable, and into any call that listens.
- Never drive a release build: with test settings it removes the user's Start with Windows entry. `odin run tools/build -- release` also replaces the user's `voz.exe`.

## Evidence

`build/verify/<time>/<feature>/` keeps the checks, the pictures, and the `voz.toml` the drive left. Nothing removes it.

## Pictures for a pull request

Pictures are never a test and never committed. Take them only when a pull request needs a before and after for a visible change; otherwise skip them.

1. Before editing, or with the change stashed: `python .claude/skills/verify-voz/voz.py pictures before`
2. With the change: `python .claude/skills/verify-voz/voz.py pictures after`. It lists what changed and writes each side by side into `build/shots/changed`.
3. Look at every picture in `changed`, and tell the user which screens you looked at and what you saw.
4. The agent that opens the pull request attaches the ones that show the change: `gh pr create ... --attach 'build/shots/changed/NAME.png#Before and after: settings page'`, or `gh pr comment NUMBER --attach ...` on an open one. If nothing visible changed, write `No visible change: <reason>` instead.

Push or open a pull request only when the user asked for it.

## Not covered

What a call hears, a device being unplugged, the tray icon and its menu, a shortcut pressed in another app, coming to the front, and Start with Windows. They need a person at the PC. Say so when the change touches one.
