#!/usr/bin/env python3
"""Drives the real voz on a hidden desktop and checks what it does.

voz.py doctor                 is this PC and checkout ready? changes nothing
voz.py prove FEATURE...|all   build voz, drive it, check the results, keep evidence
voz.py pictures before|after  draw every page to PNGs; "after" also writes what changed
"""
import ctypes as C, ctypes.wintypes as W, os, shutil, subprocess, sys, time, tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
EXE = ROOT / "build/voz-debug.exe"
SHOTS = ROOT / "build/shots"
SOURCES = ("main.odin", "audio", "config", "dsp", "shared", "ui", "tools/build")
# Push to talk stays bound, so the live microphone is never sent on.
SAFE_CONFIG = '[hotkeys]\npush_to_talk = "Ctrl+Alt+Shift+F22"\n[app]\nclose_quits = false\nstart_minimized = false\n'

# Where to click, in the window's own units: 640 by 574 at 100 % scale.
AT = {
    "tab main": (103, 22), "tab eq": (148, 22), "tab advanced": (208, 22), "tab settings": (284, 22),
    "bypass": (419, 22), "mute": (505, 22), "hide": (572, 22), "close": (612, 22),
    "noise switch": (591, 340), "gate switch": (591, 380), "output gain": (417, 460), "output gain max": (492, 460),
    "highpass switch": (591, 68), "eq point 1": (352, 338),
    "bypass shortcut": (543, 107), "close to tray": (591, 328),
}
BYPASS_FILL, MUTE_FILL = (386, 22), (472, 22)  # inside each button, left of its text
WM_CLOSE, WM_KEYDOWN, WM_KEYUP, WM_SYSCOMMAND, SC_MINIMIZE = 0x10, 0x100, 0x101, 0x112, 0xF020
WM_APP_SHOW = 0x8000 + 3  # what a second voz.exe posts to the first
VK_F23, VK_UP = 0x86, 0x26


class Failed(Exception):
    pass


class Evidence:
    def __init__(self, run, feature):
        self.dir = run / feature
        self.dir.mkdir(parents=True)
        self.failed = 0

    def say(self, line):
        print(line, flush=True)
        with open(self.dir / "checks.txt", "a", encoding="utf-8") as f:
            f.write(line + "\n")

    def check(self, ok, what):
        self.say(f"{'ok  ' if ok else 'FAIL'}  {what}")
        self.failed += not ok
        return ok


def until(test, seconds=8.0):
    end = time.monotonic() + seconds
    while True:
        value = test()
        if value or time.monotonic() > end:
            return value
        time.sleep(0.02)


def win():
    """user32, gdi32 and kernel32 with the types the calls below need."""
    u, g, k = C.WinDLL("user32"), C.WinDLL("gdi32"), C.WinDLL("kernel32")
    for f in (u.PostMessageW, u.SendMessageW):
        f.argtypes = [W.HWND, W.UINT, W.WPARAM, W.LPARAM]
    for f in (u.CreateDesktopW, u.GetDC, g.CreateCompatibleDC, g.CreateCompatibleBitmap, g.SelectObject, k.OpenMutexW):
        f.restype = C.c_void_p
    u.SetThreadDesktop.argtypes = u.CloseDesktop.argtypes = [C.c_void_p]
    u.PrintWindow.argtypes = [W.HWND, C.c_void_p, W.UINT]
    u.ReleaseDC.argtypes = [W.HWND, C.c_void_p]
    g.CreateCompatibleDC.argtypes = g.DeleteDC.argtypes = g.DeleteObject.argtypes = [C.c_void_p]
    g.CreateCompatibleBitmap.argtypes = [C.c_void_p, C.c_int, C.c_int]
    g.SelectObject.argtypes = [C.c_void_p, C.c_void_p]
    g.GetDIBits.argtypes = [C.c_void_p, C.c_void_p, W.UINT, W.UINT, C.c_void_p, C.c_void_p, W.UINT]
    k.WaitForSingleObject.argtypes = [C.c_void_p, W.DWORD]
    k.TerminateProcess.argtypes = [C.c_void_p, W.UINT]
    k.CloseHandle.argtypes = [C.c_void_p]
    return u, g, k


class STARTUPINFO(C.Structure):
    _fields_ = [("cb", W.DWORD), ("r1", W.LPWSTR), ("desktop", W.LPWSTR), ("title", W.LPWSTR)] + [
        (n, W.DWORD) for n in "x y xs ys xc yc fill flags".split()] + [("show", W.WORD), ("r2", W.WORD)] + [
        (n, C.c_void_p) for n in "r3 i o e".split()]


class PROCESS_INFORMATION(C.Structure):
    _fields_ = [("process", C.c_void_p), ("thread", C.c_void_p), ("pid", W.DWORD), ("tid", W.DWORD)]


def voz_running():
    k = win()[2]
    handle = k.OpenMutexW(0x100000, False, "Local\\voz.single-instance")
    if handle:
        k.CloseHandle(handle)
    return bool(handle)


class Voz:
    """One voz with its own settings folder, on a desktop nobody sees. Use it in a with block."""

    def __init__(self, ev, config=SAFE_CONFIG):
        self.ev, self.started, self.shots = ev, [], 0
        self.folder = ev.dir / "config"
        self.folder.mkdir()
        self.toml = self.folder / "voz.toml"
        self.toml.write_text(config, encoding="utf-8")
        self.u, self.g, self.k = win()

    def __enter__(self):
        if voz_running():
            raise Failed("another voz is running, and only one can: ask the user to quit it, never stop it yourself")
        self.u.SetProcessDpiAwarenessContext(C.c_void_p(-4))
        self.name = f"voz-verify-{os.getpid()}"
        self.desktop = self.u.CreateDesktopW(self.name, None, None, 0, 0x10000000, None)
        if not self.desktop or not self.u.SetThreadDesktop(self.desktop):
            raise Failed("couldn't make a hidden desktop, so voz was not started")
        self.launch()
        if not until(self.window, 15):
            self.__exit__()
            raise Failed("voz showed no window within 15 s")
        time.sleep(1)
        return self

    def __exit__(self, *_):
        for p in self.started:
            if self.running(p):
                self.k.TerminateProcess(p.process, 1)  # its window process ends with it
                self.k.WaitForSingleObject(p.process, 5000)
        left = until(lambda: not self.windows(), 5)
        self.ev.check(bool(left), "nothing this run started is left")

    def launch(self):
        si, p = STARTUPINFO(), PROCESS_INFORMATION()
        si.cb, si.desktop = C.sizeof(si), self.name
        os.environ["VOZ_CONFIG_DIR"] = str(self.folder)
        if not self.k.CreateProcessW(str(EXE), None, None, None, False, 0, None, str(ROOT), C.byref(si), C.byref(p)):
            raise Failed(f"couldn't start {EXE}")
        self.k.CloseHandle(p.thread)
        self.started.append(p)
        return p

    def running(self, p):
        return self.k.WaitForSingleObject(p.process, 0) != 0

    @property
    def host(self):
        return self.started[0]

    def windows(self):
        """(handle, class, pid, visible) of voz's own windows on the hidden desktop."""
        found = []

        def each(hwnd, _):
            name, pid = C.create_unicode_buffer(64), W.DWORD()
            self.u.GetClassNameW(hwnd, name, 64)
            self.u.GetWindowThreadProcessId(hwnd, C.byref(pid))
            if name.value in ("voz", "veil_platform_window"):
                found.append((hwnd, name.value, pid.value, bool(self.u.IsWindowVisible(hwnd))))
            return True
        self.u.EnumDesktopWindows(C.c_void_p(self.desktop), C.WINFUNCTYPE(C.c_bool, W.HWND, W.LPARAM)(each), 0)
        return found

    def window(self):
        return next((h for h, c, _, shown in self.windows() if c == "veil_platform_window" and shown), None)

    def window_pid(self):
        return next((pid for _, c, pid, _ in self.windows() if c == "veil_platform_window"), None)

    def post_host(self, message):
        self.u.PostMessageW(next(h for h, c, _, _ in self.windows() if c == "voz"), message, 0, 0)

    def corner(self):
        r = W.RECT()
        self.u.GetWindowRect(self.window(), C.byref(r))
        return r.left, r.top

    def lparam(self, spot):
        k = self.u.GetDpiForWindow(self.window()) / 96
        x, y = AT[spot] if isinstance(spot, str) else spot
        return int(y * k) << 16 | int(x * k)

    def mouse(self, *steps):
        # All at once: the real pointer is elsewhere, so Windows soon says the mouse left, which ends a drag.
        hwnd, posts = self.window(), [(message, held, self.lparam(spot)) for message, held, spot in steps]
        for post in posts:
            self.u.PostMessageW(hwnd, *post)
        time.sleep(0.4)

    def click(self, spot):
        self.mouse((0x200, 0, spot), (0x201, 1, spot), (0x202, 0, spot))

    def drag(self, a, b):
        (x, y), (x2, y2) = AT[a], AT[b]
        path = [(x + (x2 - x) * i / 8, y + (y2 - y) * i / 8) for i in range(1, 9)]
        self.mouse((0x200, 0, a), (0x201, 1, a), *((0x200, 1, p) for p in path), (0x202, 0, b))

    def key(self, vk):
        for message, bits in ((WM_KEYDOWN, 1), (WM_KEYUP, 0xC0000001)):
            self.u.PostMessageW(self.window(), message, vk, bits)
            time.sleep(0.05)
        time.sleep(0.3)

    def picture(self):
        from PIL import Image
        hwnd, r = self.window(), W.RECT()
        self.u.GetClientRect(hwnd, C.byref(r))
        w, h = r.right, r.bottom
        screen = self.u.GetDC(None)
        dc, bitmap = self.g.CreateCompatibleDC(screen), self.g.CreateCompatibleBitmap(screen, w, h)
        self.g.SelectObject(dc, bitmap)
        self.u.PrintWindow(hwnd, dc, 3)
        pixels = C.create_string_buffer(w * h * 4)
        header = (C.c_int32 * 10)(40, w, -h, 1 | 32 << 16, 0, 0, 0, 0, 0, 0)
        self.g.GetDIBits(dc, bitmap, 0, h, pixels, header, 0)
        self.g.DeleteDC(dc), self.g.DeleteObject(bitmap), self.u.ReleaseDC(None, screen)
        return Image.frombuffer("RGB", (w, h), pixels, "raw", "BGRX", 0, 1)

    def shot(self, name):
        self.shots += 1
        file = self.ev.dir / f"{self.shots:02}-{name}.png"
        self.picture().save(file)
        self.ev.say(f"      picture {file.relative_to(ROOT).as_posix()}")

    def colour(self, spot):
        k = self.u.GetDpiForWindow(self.window()) / 96
        return self.picture().getpixel((int(spot[0] * k), int(spot[1] * k)))

    def saved(self):
        try:
            return tomllib.loads(self.toml.read_text(encoding="utf-8"))
        except (OSError, tomllib.TOMLDecodeError):
            return {}

    def saves(self, what, test):
        """Waits until voz.toml holds what the click should have written."""
        def holds():
            try:
                return test(self.saved())
            except (KeyError, IndexError):
                return False
        self.ev.check(bool(until(holds)), f"voz.toml: {what}")


def far(a, b):
    return max(abs(x - y) for x, y in zip(a, b)) > 60


def prove_window(ev):
    with Voz(ev) as v:
        ev.check(v.window_pid() not in (None, v.host.pid), "the window runs in its own process")
        at = v.corner()
        v.shot("open")
        v.click("close")
        ev.check(until(lambda: not v.window()) and v.running(v.host), "Close hides it and voz keeps running")
        second = v.launch()
        ev.check(bool(until(v.window)), "starting voz again shows the window")
        ev.check(bool(until(lambda: not v.running(second))), "and the second voz.exe ends")
        ev.check(v.corner() == at, "the window is where it was")
        v.click("hide")
        ev.check(bool(until(lambda: not v.window())), "the Hide button hides it")
        v.post_host(WM_APP_SHOW)
        until(v.window)
        v.u.PostMessageW(v.window(), WM_SYSCOMMAND, SC_MINIMIZE, 0)
        ev.check(bool(until(lambda: not v.window())), "minimising from the taskbar hides it")
        ev.check(bool(until(lambda: v.window_pid() is None, 25)) and v.running(v.host), "the hidden window's process ends, and voz runs on")
        v.post_host(WM_APP_SHOW)
        ev.check(bool(until(v.window, 15)) and v.corner() == at, "it opens again in the same place")
        v.shot("reopened")


def prove_processing(ev):
    with Voz(ev) as v:
        off = v.colour(BYPASS_FILL), v.colour(MUTE_FILL)
        v.shot("before")
        v.click("bypass")
        v.saves("bypass is on", lambda t: t["bypass"] is True)
        ev.check(far(off[0], v.colour(BYPASS_FILL)), "the Bypass button is filled")
        v.click("mute")
        ev.check(bool(until(lambda: far(off[1], v.colour(MUTE_FILL)))), "the Mute button is filled")
        ev.check("mute" not in v.saved(), "mute is not saved")
        v.shot("bypassed-muted")
        v.click("mute"), v.click("bypass")
        v.saves("bypass is off again", lambda t: t["bypass"] is False)
        ev.check(bool(until(lambda: not far(off[1], v.colour(MUTE_FILL)))), "the Mute button is empty again")
        v.click("noise switch"), v.click("gate switch")
        v.saves("noise suppression and the gate are off", lambda t: not t["noise"]["on"] and not t["gate"]["on"])
        v.drag("output gain", "output gain max")
        v.saves("output gain is above 20 dB", lambda t: t["output_gain_db"] > 20)
        v.shot("after")


def prove_eq(ev):
    with Voz(ev) as v:
        v.click("tab eq")
        v.shot("before")
        v.click("highpass switch")
        v.saves("the high-pass is off", lambda t: t["highpass"]["on"] is False)
        band = v.saved()["eq"][0]
        v.click("eq point 1")
        for _ in range(8):
            v.key(VK_UP)
        v.saves(f"band 1 is louder than its {band['gain_db']} dB", lambda t: t["eq"][0]["gain_db"] > band["gain_db"] + 3)
        v.shot("after")
        v.click("tab advanced")
        v.shot("advanced")


def prove_settings(ev):
    with Voz(ev) as v:
        v.click("tab settings")
        v.shot("before")
        v.click("bypass shortcut")
        v.shot("recording")
        v.key(VK_F23)
        v.saves("Bypass is bound to F23", lambda t: t["hotkeys"]["toggle_bypass"] == "F23")
        v.click("close to tray")
        v.saves("closing quits", lambda t: t["app"]["close_quits"] is True)
        v.shot("after")
        v.click("close")
        ev.check(bool(until(lambda: not v.running(v.host))), "with Close to tray off, Close ends voz")


def prove_config_file(ev):
    with Voz(ev) as v:
        off = v.colour(BYPASS_FILL)
        v.shot("before")
        v.toml.write_text("bypass = true\noutput_gain_db = 6\n" + SAFE_CONFIG, encoding="utf-8")
        ev.check(bool(until(lambda: far(off, v.colour(BYPASS_FILL)))), "an edit to voz.toml shows in the open window")
        v.shot("edited")
        v.toml.write_text("not settings\n", encoding="utf-8")
        time.sleep(1.5)
        ev.check(far(off, v.colour(BYPASS_FILL)), "a garbled voz.toml changes nothing")
        v.click("noise switch")
        v.saves("the next change writes a whole file again, with the edit in it",
                lambda t: t["bypass"] is True and t["output_gain_db"] == 6 and not t["noise"]["on"])


def prove_audio(ev):
    done = tool("test", capture=True)
    (ev.dir / "tests.txt").write_text(done.stdout + done.stderr, encoding="utf-8")
    ev.check(done.returncode == 0, "the tests pass, among them the sound chain against its reference, mute and the monitor's buffer")
    ev.say("      not checked: what a call hears. No live microphone or VB-Cable was listened to")


FEATURES = {"window": prove_window, "processing": prove_processing, "eq": prove_eq, "settings": prove_settings,
            "config-file": prove_config_file, "audio": prove_audio}


def tool(*args, capture=False):
    return subprocess.run(["odin", "run", "tools/build", "--", *args], cwd=ROOT, capture_output=capture, text=True, encoding="utf-8", errors="replace")


def newest_source():
    files = (f for s in SOURCES for f in ([ROOT / s] if (ROOT / s).is_file() else (ROOT / s).rglob("*.*")))
    return max(files, key=lambda f: f.stat().st_mtime)


def doctor():
    bad = 0

    def line(ok, good, problem):
        nonlocal bad
        bad += not ok
        print("ok   " if ok else "FAIL ", good if ok else problem)
    line(shutil.which("odin"), "odin is on PATH", "odin isn't on PATH")
    try:
        import PIL
        line(True, f"Pillow {PIL.__version__}", "")
    except ImportError:
        line(False, "", "Pillow is missing: pip install pillow")
    line(os.environ.get("VOZ_VEIL") or (ROOT / "../veil/src").is_dir() or any(ROOT.glob("build/veil/*/")), "veil is here to build with",
         "no veil checkout beside voz (see README, Build)")
    line(not voz_running(), "no voz is running", "voz is running, and only one can: ask the user to quit it, never stop it yourself")
    if EXE.exists():
        new = newest_source()
        line(True, "build/voz-debug.exe is " + ("current" if EXE.stat().st_mtime >= new.stat().st_mtime else f"older than {new.relative_to(ROOT)}; prove rebuilds it"), "")
    else:
        print("ok    not built yet; prove builds it")
    return bad


def prove(names):
    names = list(FEATURES) if names == ["all"] else names
    unknown = [n for n in names if n not in FEATURES]
    if unknown or not names:
        sys.exit(f"features: {', '.join(FEATURES)}, all")
    if tool("build").returncode:
        sys.exit("voz didn't build")
    run = ROOT / "build/verify" / time.strftime("%Y%m%d-%H%M%S")
    failed = []
    for name in names:
        print(f"\n{name}")
        ev = Evidence(run, name)
        try:
            FEATURES[name](ev)
        except Failed as e:
            ev.check(False, str(e))
        if ev.failed:
            failed.append(name)
    print(f"\nevidence: {run.relative_to(ROOT).as_posix()}")
    print(f"FAILED: {', '.join(failed)}" if failed else f"proven: {', '.join(names)}")
    return len(failed)


def compare(before, after, out):
    from PIL import Image, ImageChops
    old, new = ({p.name for p in d.glob("*.png")} for d in (before, after))
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)
    changed = 0
    for name in sorted(old | new):
        pair = [Image.open(d / name).convert("RGB") for d, names in ((before, old), (after, new)) if name in names]
        if len(pair) == 2 and pair[0].size == pair[1].size and max(hi for _, hi in ImageChops.difference(*pair).getextrema()) <= 2:
            continue
        sheet = Image.new("RGB", (sum(i.width for i in pair) + 16 * (len(pair) - 1), max(i.height for i in pair)), "magenta")
        x = 0
        for i in pair:
            sheet.paste(i, (x, 0))
            x += i.width + 16
        sheet.save(out / name)
        changed += 1
        print("changed" if len(pair) == 2 else "added" if name in new else "removed", (out / name).relative_to(ROOT).as_posix())
    print(f"{changed} of {len(old | new)} pictures changed")


def pictures(which):
    if which == "after" and not any((SHOTS / "before").glob("*.png")):
        sys.exit("no pictures from before: take them on the unchanged code first (pictures before)")
    shutil.rmtree(SHOTS / which, ignore_errors=True)
    if tool("snapshot", str(SHOTS / which)).returncode:
        sys.exit("couldn't draw the pages")
    if which == "after":
        compare(SHOTS / "before", SHOTS / "after", SHOTS / "changed")
    return 0


def main(args):
    match args:
        case ["doctor"]: return doctor()
        case ["prove", *names]: return prove(names)
        case ["pictures", ("before" | "after") as which]: return pictures(which)
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    sys.exit(min(main(sys.argv[1:]), 125))
