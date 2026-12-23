package tests

import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf16"

import "../config"
import "../dsp"

@(test)
config_round_trip :: proc(t: ^testing.T) {
	a := config.config_default()
	testing.expect(t, !a.monitor.on, "monitoring defaults to off")
	testing.expect(t, a.monitor.volume_db == dsp.MONITOR_DB_DEFAULT)
	a.monitor.on = true
	a.monitor.volume_db = -12.5
	config.name_set(&a.monitor.device, "a\"b\\c\x01")
	a.params.output_gain_db = -a.params.output_gain_db // default 0, so -0 at runtime
	a.params.eq[3] = {.Low_Shelf, 120, 0.7, -3.25}
	a.params.comp_ratio = 2.5
	config.name_set(&a.devices.capture, "Microphone (USB Audio — Ünïcode)")
	config.name_set(&a.devices.playback, "CABLE Input (VB-Audio Virtual Cable)")
	a.hotkeys[.Toggle_Bypass] = {mods = {.Ctrl, .Shift}, key = .B}
	a.hotkeys[.Toggle_Mute] = {mods = {.Super, .Alt}, key = .Num0}
	a.hotkeys[.Push_To_Talk] = {mods = {}, key = .F13}
	a.start_with_windows = true

	buf: [config.MAX_FILE]u8
	n := config.config_format(&a, buf[:])
	testing.expect(t, n > 0)

	out := string(buf[:n])
	testing.expect(t, strings.contains(out, `device = "a\"b\\c\u0001"`), "strings escaped")
	testing.expect(t, !strings.contains(out, "= +") && !strings.contains(out, "= -0 "), "no + signs or -0")

	b: config.Config
	config.config_parse(out, &b)
	testing.expectf(t, a == b, "round trip mismatch:\n%s", out)
}

// The window changes one thing from a copy that is out of date: everything else stays as voz has it.
@(test)
config_merge_keeps_other_changes :: proc(t: ^testing.T) {
	was := config.config_default()
	c, now := was, was
	c.params.bypass = true // a shortcut, meanwhile
	c.params.eq[1].gain_db = 5
	c.hotkeys[.Push_To_Talk] = {{}, .F13}

	now.params.eq[1].freq_hz = 500
	now.params.eq[3].kind = .Peaking
	now.monitor.on = true
	now.close_quits = !was.close_quits
	now.hotkeys[.Toggle_Mute] = {{.Ctrl}, .M}
	config.name_set(&now.devices.capture, "Yeti")

	want := now
	want.params.bypass = true
	want.params.eq[1].gain_db = 5
	want.hotkeys[.Push_To_Talk] = {{}, .F13}
	config.config_merge(&c, &was, &now)
	testing.expect(t, c == want)
}

// Much over 1 and a shelf's filter is all NaN, however the band got there.
@(test)
config_shelf_slope_stops_at_one :: proc(t: ^testing.T) {
	c := config.config_default()
	config.config_parse("[[eq]]\nkind = \"low_shelf\"\nq = 6\n", &c) // the file, at start or on reload
	testing.expect_value(t, c.params.eq[0].q, 1)

	c.params.eq[1].q = 8 // a peak may be that narrow, until it turns into a shelf
	config.config_sanitize(&c)
	testing.expect_value(t, c.params.eq[1].q, 8)
	config.config_parse("[[eq]]\n[[eq]]\nkind = \"high_shelf\"\n", &c)
	testing.expect_value(t, c.params.eq[1].q, 1)

	// The window narrows a peak that the file has meanwhile made a shelf.
	was := config.config_default()
	now, host := was, was
	now.params.eq[0].q = 5
	host.params.eq[0].kind = .Low_Shelf
	config.config_merge(&host, &was, &now)
	testing.expect_value(t, host.params.eq[0].q, 1)
}

@(test)
config_ignores_junk_and_sanitizes :: proc(t: ^testing.T) {
	c := config.config_default()
	text := `
# comment
; also comment
unknown_key = 5
no equals sign
highpass_hz = nan
comp_ratio=0
  eq0_kind   =  high_shelf
eq1_kind = bogus
gate_thresh_db = -1e30
input_gain_db = not_a_number
`
	config.config_parse(text, &c)
	d := dsp.params_default()
	testing.expect(t, c.params.highpass_hz == 80, "NaN falls back to default")
	testing.expect(t, c.params.comp_ratio == 1, "ratio clamped to >= 1")
	testing.expect(t, c.params.eq[0].kind == .High_Shelf)
	testing.expect(t, c.params.eq[1].kind == d.eq[1].kind, "bad enum keeps value")
	testing.expect(t, c.params.gate_thresh_db == -90)
	testing.expect(t, c.params.input_gain_db == d.input_gain_db)
	testing.expect(t, !config.config_parse("", &c) && !config.config_parse("\x00[junk\nx = 1", &c), "nothing to reload from")

	config.config_parse("[monitor]\non = true\nvolume_db = 100\ndevice = \"Speakers\"\n", &c)
	testing.expect(t, c.monitor.on)
	testing.expect(t, c.monitor.volume_db == dsp.MONITOR_DB_MAX)
	testing.expect(t, config.name_string(&c.monitor.device) == "Speakers")

	config.config_parse("monitor.volume_db = -1000\n", &c)
	testing.expect(t, c.monitor.volume_db == dsp.MONITOR_DB_MIN)
	config.config_parse("[monitor]\nvolume_db = nan\n", &c)
	testing.expect(t, c.monitor.volume_db == dsp.MONITOR_DB_DEFAULT)
}

@(test)
config_reads_toml :: proc(t: ^testing.T) {
	c := config.config_default()
	text := `
bypass = false   # trailing comment
gate.on = false

[highpass]
hz = 120

[[eq]]
kind = "low_shelf"
hz = 0x64
[[eq]]
kind = 'off'

[mystery]
hz = 999

[devices]
capture = "Mic \"Pro\" \u00e9 #1"   # quotes, escape and '#' inside the string
playback = 'C:\literal'

[app]
close_quits = false
`
	config.config_parse(text, &c)
	testing.expect(t, !c.params.gate_on, "dotted root key")
	testing.expect(t, c.params.highpass_hz == 120)
	testing.expect(t, c.params.eq[0].kind == .Low_Shelf)
	testing.expect(t, c.params.eq[0].freq_hz == 100, "hex number")
	testing.expect(t, c.params.eq[1].kind == .Off, "second [[eq]] is band 2")
	testing.expect(t, c.params.eq[2] == dsp.params_default().eq[2], "bands not in the file keep defaults")
	testing.expect_value(t, config.name_string(&c.devices.capture), "Mic \"Pro\" é #1")
	testing.expect_value(t, config.name_string(&c.devices.playback), `C:\literal`)
	testing.expect(t, !c.close_quits)
}

// An existing voz.ini (flat keys, + signs, bare device names) loads the same as before.
@(test)
config_migrates_voz_ini :: proc(t: ^testing.T) {
	c := config.config_default()
	text := `# voz settings
bypass = false
input_gain_db = -1.5
highpass_hz = +80
gate_release_ms = +130
eq1_kind = peaking
eq1_hz = +515
eq1_db = +9
eq2_kind = high_shelf
playback_device = AORUS FO27Q2 (NVIDIA High Definition Audio)
capture_device = Mic #2
close_quits = true
`
	config.config_parse(text, &c)
	testing.expect(t, c.params.input_gain_db == -1.5)
	testing.expect(t, c.params.gate_release_ms == 130)
	testing.expect(t, c.params.eq[1].freq_hz == 515 && c.params.eq[1].gain_db == 9)
	testing.expect(t, c.params.eq[2].kind == .High_Shelf)
	testing.expect_value(t, config.name_string(&c.devices.playback), "AORUS FO27Q2 (NVIDIA High Definition Audio)")
	testing.expect_value(t, config.name_string(&c.devices.capture), "Mic #2")
}

@(test)
hotkeys_as_text :: proc(t: ^testing.T) {
	hk, ok := config.hotkey_parse(" ctrl + Shift+b ")
	testing.expect(t, ok && hk == config.Hotkey{{.Ctrl, .Shift}, .B})
	hk, ok = config.hotkey_parse("Cmd+Option+F9")
	testing.expect(t, ok && hk == config.Hotkey{{.Super, .Alt}, .F9})
	hk, ok = config.hotkey_parse("MediaPlayPause")
	testing.expect(t, ok && hk == config.Hotkey{{}, .Media_Play_Pause})
	hk, ok = config.hotkey_parse("")
	testing.expect(t, ok && hk.key == .None, "empty is unbound")
	for bad in ([]string{"Ctrl+Shift", "Ctrl+A+B", "Ctrl+Nope", "+"}) {
		_, ok = config.hotkey_parse(bad)
		testing.expectf(t, !ok, "%q should not parse", bad)
	}

	buf: [64]u8
	testing.expect_value(t, config.hotkey_format({{.Alt, .Ctrl}, .Page_Up}, buf[:]), "Ctrl+Alt+PageUp")

	c := config.config_default()
	for bound in c.hotkeys do testing.expect(t, bound.key == .None, "nothing is bound by default")
	config.config_parse("[hotkeys]\ntoggle_bypass = \"Ctrl+Alt+M\"  # mute-ish\npush_to_talk = \"F13\"\n", &c)
	testing.expect(t, c.hotkeys[.Toggle_Bypass] == config.Hotkey{{.Ctrl, .Alt}, .M})
	testing.expect(t, c.hotkeys[.Push_To_Talk] == config.Hotkey{{}, .F13})
	config.config_parse("[hotkeys]\ntoggle_bypass = \"Ctrl+Bogus\"\n", &c)
	testing.expect(t, c.hotkeys[.Toggle_Bypass].key == .M, "a bad shortcut keeps the old one")

	out: [config.MAX_FILE]u8
	n := config.config_format(&c, out[:])
	testing.expect(t, strings.contains(string(out[:n]), `toggle_bypass = "Ctrl+Alt+M"`))
}

// A config.Path for name in dir.
path_in :: proc(dir, name: string) -> (p: config.Path, s: string) {
	s = strings.concatenate({dir, "/", name}, context.temp_allocator)
	when ODIN_OS == .Windows do utf16.encode_string(p[:len(p) - 1], s)
	else do copy(p[:len(p) - 1], s)
	return
}
_ :: utf16 // used only on Windows

@(test)
config_load_and_save_on_disk :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "voz-test-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	toml, toml_file := path_in(dir, "voz.toml")
	_, ini_file := path_in(dir, "voz.ini")
	load :: proc(path: ^config.Path) -> (config.Load, config.Config) {
		c := config.config_default()
		return config.config_load(path, &c), c
	}

	got, c := load(&toml)
	testing.expect_value(t, got, config.Load.Missing)
	testing.expect(t, !os.exists(toml_file), "a first run writes nothing")

	testing.expect(t, os.write_entire_file(ini_file, "highpass_hz = +123\n") == nil)
	got, c = load(&toml)
	testing.expect_value(t, got, config.Load.Loaded)
	testing.expect(t, c.params.highpass_hz == 123 && os.exists(toml_file), "voz.ini carried over")

	c.hotkeys[.Push_To_Talk] = {{}, .F13}
	testing.expect(t, config.config_save(&toml, &c))
	got2, back := load(&toml)
	testing.expect(t, got2 == .Loaded && back == c, "what was saved")

	// There, but with nothing to read: voz.ini beside it isn't used instead, and it is left alone.
	for text in ([]string{"", "\x00\x00\x00\x00", "# only a note\n"}) {
		testing.expect(t, os.write_entire_file(toml_file, text) == nil)
		got, c = load(&toml)
		testing.expectf(t, got == .Unusable && c == config.config_default(), "%q: %v", text, got)
		left, _ := os.read_entire_file(toml_file, context.temp_allocator)
		testing.expectf(t, string(left) == text, "%q was rewritten", text)
	}

	// A long file is read to the end, and one too long for that isn't read in part.
	Long :: struct { size: int, want: config.Load }
	for l in ([]Long{{10_000, .Loaded}, {config.MAX_FILE, .Unusable}}) {
		long := strings.concatenate({"bypass = true\n#", strings.repeat("-", l.size, context.temp_allocator), "\nhighpass.hz = 200\n"}, context.temp_allocator)
		testing.expect(t, os.write_entire_file(toml_file, long) == nil)
		got, c = load(&toml)
		testing.expect_value(t, got, l.want)
		testing.expect(t, got == .Loaded ? c.params.highpass_hz == 200 : !c.params.bypass)
	}

	// Can't be read or written at all.
	testing.expect(t, os.remove(toml_file) == nil && os.make_directory(toml_file) == nil)
	got, c = load(&toml)
	testing.expect_value(t, got, config.Load.Unusable)
	testing.expect(t, !config.config_save(&toml, &c), "a failed save says so")
}
