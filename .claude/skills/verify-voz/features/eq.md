# EQ and Advanced

The EQ page shows the curve with a point for each band. Advanced holds the finer gate and compressor settings.

## Sub-features

- `high-pass`: a switch and its frequency.
- `points`: drag, scroll or use the arrow keys; double-click resets.
- `advanced`: voice detection, ratio, attack and release.

## How to get to it (user POV)

- The EQ and Advanced tabs.

## Driving it with voz.py

Preconditions: no voz is running.

- **The high-pass and a point.** `python .claude/skills/verify-voz/voz.py prove eq`. It moves the point with the arrow keys.
- **Dragging and scrolling a point.** The test `eq_point_drag_and_scroll`: `odin run tools/build -- test`.

## Gotchas

- Windows says the mouse left a window that the real pointer isn't over, and that ends a drag. So a drag here lasts one frame: enough for a slider, not for a point.
- The Advanced page is pictured only. No check changes a value on it.
