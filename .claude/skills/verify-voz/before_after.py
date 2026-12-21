"""before_after.py BEFORE_DIR AFTER_DIR OUT_DIR: writes one side-by-side PNG per picture that changed, and lists them."""
import sys
from pathlib import Path
from PIL import Image, ImageChops

before, after, out = map(Path, sys.argv[1:4])
names = lambda d: {p.relative_to(d) for p in d.rglob("*.png")}
old, new = names(before), names(after)
if not old and not new:
    sys.exit("no pictures in either folder")
out.mkdir(parents=True, exist_ok=True)
for p in sorted(old | new):
    a = Image.open(before / p).convert("RGB") if p in old else None
    b = Image.open(after / p).convert("RGB") if p in new else None
    target = out / "-".join(p.parts)
    if a and b and a.size == b.size:
        if max(hi for _, hi in ImageChops.difference(a, b).getextrema()) <= 2:
            target.unlink(missing_ok=True)  # left from an earlier run
            continue
    sheet = Image.new("RGB", (sum(i.width for i in (a, b) if i) + 16, max(i.height for i in (a, b) if i)), "magenta")
    x = 0
    for i in (a, b):
        if i:
            sheet.paste(i, (x, 0))
            x += i.width + 16
    sheet.save(target)
    print("changed" if a and b else "added" if b else "removed", target)
print(f"{len(old | new)} pictures looked at")
