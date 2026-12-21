---
name: verify-voz
description: Show that a voz change works in the real app, and take before and after pictures of its pages. Use after changing ui/, the tray, settings or the window process, or when a PR needs pictures.
---

# Verify voz

Run from the repo root in Git Bash. Tests come first: `odin run tools/build -- test`. Pictures are never a test and never committed.

## Pictures, before and after

1. Before editing (or with the change stashed): `odin run tools/build -- snapshot build/shots/before`
2. With the change: `odin run tools/build -- snapshot build/shots/after`
3. `python .claude/skills/verify-voz/before_after.py build/shots/before build/shots/after build/shots/changed`

After any visual change, take both sets, read every picture in `changed`, and tell the user which screens you looked at and what you saw. No test judges looks, so this is the only check. The scripts need Pillow (`pip install pillow`).

## The real app

`python .claude/skills/verify-voz/drive.py "$PWD/build/voz-debug.exe" <tag> "$PWD/build/drive"`

It runs voz on a hidden desktop: shows, hides, minimises, reopens and starts it twice, prints memory and CPU, and saves pictures in `build/drive/live`, named after the tag. It stops only what it started.

- Build the exe first with `odin run tools/build -- build`, never `release`: that replaces the user's voz.exe. Don't drive a release exe either: starting one with the test settings removes the user's Start with Windows entry.
- Only one voz runs at a time. If the user's is running, the script stops with a message: ask them to quit it, never stop it yourself.
- Never start voz on the user's desktop, and keep push-to-talk bound in the test settings, or the live microphone goes to VB-Cable.
- Can't be checked there: coming to the front, real shortcuts, unplugging a device. Say so.

## In a pull request

The agent that opens the pull request adds the pictures itself. Attach the side-by-side files from `build/shots/changed`, only the ones that show the change:

`gh pr create --title "..." --body-file body.md --attach 'build/shots/changed/NAME.png#Before and after: settings page'`

For an open pull request use `gh pr comment NUMBER --attach ...`. GitHub hosts the files, so nothing is committed. Up to 50 per command. If nothing visible changed, write `No visible change: <reason>` instead. Only push or open a pull request when the user asked for it.
