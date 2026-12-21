# Window and tray

voz sits in the tray and shows its window when asked. The window is a second process that ends a while after it is hidden.

## Sub-features

- `hide`: the Hide button, the taskbar, and Close when Close to tray is on.
- `show`: from the tray, or by starting voz again.
- `place`: it comes back where it was.
- `end`: the hidden window's process goes away, and voz runs on.

## How to get to it (user POV)

- Run `voz.exe`, click the tray icon, or use the buttons in the title bar.

## Driving it with voz.py

Preconditions: no voz is running (`doctor` says).

- **All of it.** `python .claude/skills/verify-voz/voz.py prove window`. It takes about 30 s, because the window's process lingers for 15 s.

## Gotchas

- The hidden desktop has no taskbar, so the tray icon and its menu aren't driven. The script sends the message that a second `voz.exe` sends.
- Coming in front of other windows can't be seen there.
