package config

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import "../dsp"

// voz.toml: the subset of TOML that voz writes. Root keys, [tables], [[eq]] array tables,
// `# comments`, booleans, numbers (incl. 0x), "basic" and 'literal' strings, and dotted keys
// at the root (`gate.on = true`). Unknown keys are ignored, missing keys keep their defaults.
// Also reads the old flat voz.ini keys (`eq0_hz = +145`), so an existing voz.ini migrates.
// Everything is table driven over byte offsets into Config, so adding a field is one line.
// No heap: parsing reads a caller-provided buffer, formatting writes into one.

MAX_FILE :: 64 * 1024 // a longer file isn't read at all, rather than cut short
NAME_MAX :: 255

Name :: struct {
	len: u8,
	buf: [NAME_MAX]u8, // UTF-8, not NUL terminated
}

name_string :: proc "contextless" (n: ^Name) -> string { return string(n.buf[:n.len]) }

name_set :: proc "contextless" (n: ^Name, s: string) {
	n.len = u8(copy(n.buf[:], s))
	for i in int(n.len) ..< NAME_MAX do n.buf[i] = 0 // so two Configs with the same names compare equal
}

// Match devices by name; IDs aren't stable across reboots. Empty = system default.
Device_Choice :: struct {
	capture:  Name,
	playback: Name,
}

// Hear yourself: the processed voice on a second output, e.g. headphones. Off by default.
Monitor_Choice :: struct {
	on:        bool,
	device:    Name, // "" = system default output
	volume_db: f32,
}

Config :: struct {
	params:          dsp.Params,
	devices:         Device_Choice,
	monitor:         Monitor_Choice,
	hotkeys:         [Hotkey_Action]Hotkey,
	start_minimized: bool,
	close_quits:     bool, // closing the window exits voz instead of hiding it to the tray
	start_with_windows: bool, // opt-in; see AUTOSTART_ALLOWED
}

// Only ship builds (-define:VOZ_SHIP=true, not -debug) may register voz to start with Windows.
// Dev, debug and test builds never touch the registry, whatever start_with_windows says.
AUTOSTART_ALLOWED :: #config(VOZ_SHIP, false) && !ODIN_DEBUG

config_default :: proc "contextless" () -> Config {
	return {params = dsp.params_default(), monitor = {volume_db = dsp.MONITOR_DB_DEFAULT}, start_minimized = false, close_quits = true, start_with_windows = false} // debug defaults: window shows, close quits
}

Load :: enum u8 {
	Loaded,
	Missing,  // neither voz.toml nor voz.ini: a first run
	Unusable, // there is a voz.toml, but no setting can be read from it
}

// Applies voz.toml onto out (which should hold defaults). If there is none yet, migrates voz.ini
// from the same folder: reads it and writes voz.toml, leaving voz.ini as it was.
config_load :: proc(path: ^Path, out: ^Config) -> Load {
	if ok, found := config_read(path, out); ok && found do return .Loaded
	if !config_missing(path) do return .Unusable
	old := path^
	l := 0
	for old[l] != 0 do l += 1
	if l < 5 do return .Missing
	old[l - 4], old[l - 3], old[l - 2], old[l - 1] = 'i', 'n', 'i', 0 // ".toml" -> ".ini"
	if ok, _ := config_read(&old, out); !ok do return .Missing
	config_save(path, out)
	return .Loaded
}

// path + ".tmp", which config_save writes and then renames; ok is false if it doesn't fit.
@(private)
path_tmp :: proc(path: ^Path) -> (tmp: Path, ok: bool) {
	l := 0
	for path[l] != 0 do l += 1
	if l + 5 >= PATH_MAX do return
	tmp = path^
	tmp[l], tmp[l + 1], tmp[l + 2], tmp[l + 3], tmp[l + 4] = '.', 't', 'm', 'p', 0
	return tmp, true
}

// Key table

@(private) Kind :: enum u8 { Bool, F32, EQ_Kind, Name, Hotkey }

// Each section is a TOML table, in file order. Eq is an array of tables: one [[eq]] per band.
@(private) Sec :: enum u8 { Root, Highpass, Noise, Gate, Eq, Compressor, Limiter, Devices, Monitor, Hotkeys, App }

@(private) Sec_Info :: struct {
	name:   string,
	note:   string,
	count:  int,     // > 1: array of tables, entry i at offset + i * stride
	stride: uintptr,
}

@(private) EQ_BANDS :: len(dsp.Params{}.eq)

@(private, rodata)
SECS := [Sec]Sec_Info{
	.Root       = {"",           "",                                                          1, 0},
	.Highpass   = {"highpass",   "cuts rumble below hz: desk bumps, hum, plosives",           1, 0},
	.Noise      = {"noise",      "RNNoise suppression of fans, keyboards, room noise",        1, 0},
	.Gate       = {"gate",       "mutes the mic between words",                               1, 0},
	.Eq         = {"eq",         "EQ bands in order; kind = off | peaking | low_shelf | high_shelf", EQ_BANDS, size_of(dsp.EQ_Band)},
	.Compressor = {"compressor", "evens out loud and quiet speech",                           1, 0},
	.Limiter    = {"limiter",    "last stage: the output never goes above the ceiling",      1, 0},
	.Devices    = {"devices",    "matched by name; \"\" = system default (playback: VB-Cable)", 1, 0},
	.Monitor    = {"monitor",    "hear yourself on headphones; device \"\" = default output, never VB-Cable", 1, 0},
	.Hotkeys    = {"hotkeys",    "global shortcuts, e.g. \"Ctrl+Shift+B\"; \"\" = none",           1, 0},
	.App        = {"app",        "",                                                          1, 0},
}

@(private) Setting :: struct {
	sec:    Sec,
	name:   string,
	kind:   Kind,
	offset: uintptr,
	note:   string,
	legacy: string, // voz.ini name; for Eq, the suffix after "eqN_"
}

@(private) P  :: offset_of(Config, params)
@(private) EB :: P + offset_of(dsp.Params, eq)
@(private) HK :: offset_of(Config, hotkeys)
@(private) DV :: offset_of(Config, devices)
@(private) MO :: offset_of(Config, monitor)

@(private, rodata)
KEYS := [?]Setting{
	{.Root, "bypass",         .Bool, P + offset_of(dsp.Params, bypass),         "true: pass the mic through untouched", "bypass"},
	{.Root, "input_gain_db",  .F32,  P + offset_of(dsp.Params, input_gain_db),  "-24 .. 24", "input_gain_db"},
	{.Root, "output_gain_db", .F32,  P + offset_of(dsp.Params, output_gain_db), "-24 .. 24", "output_gain_db"},

	{.Highpass, "on", .Bool, P + offset_of(dsp.Params, highpass_on), "", "highpass_on"},
	{.Highpass, "hz", .F32,  P + offset_of(dsp.Params, highpass_hz), "20 .. 400", "highpass_hz"},

	{.Noise, "on",       .Bool, P + offset_of(dsp.Params, ns_on),       "", "ns_on"},
	{.Noise, "strength", .F32,  P + offset_of(dsp.Params, ns_strength), "0 .. 1", "ns_strength"},

	{.Gate, "on",              .Bool, P + offset_of(dsp.Params, gate_on),           "", "gate_on"},
	{.Gate, "threshold_db",    .F32,  P + offset_of(dsp.Params, gate_thresh_db),    "-90 .. 0; opens above this level", "gate_thresh_db"},
	{.Gate, "floor_db",        .F32,  P + offset_of(dsp.Params, gate_floor_db),     "-90 .. 0; level while closed", "gate_floor_db"},
	{.Gate, "attack_ms",       .F32,  P + offset_of(dsp.Params, gate_attack_ms),    "0 .. 100", "gate_attack_ms"},
	{.Gate, "hold_ms",         .F32,  P + offset_of(dsp.Params, gate_hold_ms),      "0 .. 1000", "gate_hold_ms"},
	{.Gate, "release_ms",      .F32,  P + offset_of(dsp.Params, gate_release_ms),   "0 .. 2000", "gate_release_ms"},
	{.Gate, "voice",           .Bool, P + offset_of(dsp.Params, gate_voice),        "open on detected speech, not level", "gate_voice"},
	{.Gate, "voice_threshold", .F32,  P + offset_of(dsp.Params, gate_voice_thresh), "0.05 .. 0.95", "gate_voice_thresh"},

	{.Eq, "kind",    .EQ_Kind, EB + offset_of(dsp.EQ_Band, kind),    "", "kind"},
	{.Eq, "hz",      .F32,     EB + offset_of(dsp.EQ_Band, freq_hz), "20 .. 21600", "hz"},
	{.Eq, "q",       .F32,     EB + offset_of(dsp.EQ_Band, q),       "0.1 .. 10; higher is narrower; shelf slope up to 1", "q"},
	{.Eq, "gain_db", .F32,     EB + offset_of(dsp.EQ_Band, gain_db), "-24 .. 24", "db"},

	{.Compressor, "on",           .Bool, P + offset_of(dsp.Params, comp_on),         "", "comp_on"},
	{.Compressor, "threshold_db", .F32,  P + offset_of(dsp.Params, comp_thresh_db),  "-60 .. 0", "comp_thresh_db"},
	{.Compressor, "ratio",        .F32,  P + offset_of(dsp.Params, comp_ratio),      "1 .. 20", "comp_ratio"},
	{.Compressor, "attack_ms",    .F32,  P + offset_of(dsp.Params, comp_attack_ms),  "0 .. 200", "comp_attack_ms"},
	{.Compressor, "release_ms",   .F32,  P + offset_of(dsp.Params, comp_release_ms), "0 .. 2000", "comp_release_ms"},
	{.Compressor, "makeup_db",    .F32,  P + offset_of(dsp.Params, comp_makeup_db),  "0 .. 24", "comp_makeup_db"},

	{.Limiter, "on",         .Bool, P + offset_of(dsp.Params, limiter_on),         "", ""},
	{.Limiter, "ceiling_db", .F32,  P + offset_of(dsp.Params, limiter_ceiling_db), "-12 .. 0", ""},

	{.Devices, "capture",  .Name, DV + offset_of(Device_Choice, capture),  "", "capture_device"},
	{.Devices, "playback", .Name, DV + offset_of(Device_Choice, playback), "", "playback_device"},

	{.Monitor, "on",        .Bool, MO + offset_of(Monitor_Choice, on),        "speakers can feed back into the mic", ""},
	{.Monitor, "device",    .Name, MO + offset_of(Monitor_Choice, device),    "", ""},
	{.Monitor, "volume_db", .F32,  MO + offset_of(Monitor_Choice, volume_db), "-40 .. 6", ""},

	{.Hotkeys, "toggle_bypass", .Hotkey, HK + uintptr(Hotkey_Action.Toggle_Bypass) * size_of(Hotkey), "bypass on / off", ""},
	{.Hotkeys, "toggle_mute",   .Hotkey, HK + uintptr(Hotkey_Action.Toggle_Mute) * size_of(Hotkey),   "mute on / off", ""},
	{.Hotkeys, "push_to_talk",  .Hotkey, HK + uintptr(Hotkey_Action.Push_To_Talk) * size_of(Hotkey),  "when set: muted except while held", ""},

	{.App, "start_minimized",    .Bool, offset_of(Config, start_minimized),    "start hidden in the tray", "start_minimized"},
	{.App, "close_quits",        .Bool, offset_of(Config, close_quits),        "false: closing keeps voz in the tray", "close_quits"},
	{.App, "start_with_windows", .Bool, offset_of(Config, start_with_windows), "opt-in; release builds only", "start_with_windows"},
}

@(private, rodata)
EQ_KIND_NAMES := [dsp.EQ_Kind]string{
	.Off        = "off",
	.Peaking    = "peaking",
	.Low_Shelf  = "low_shelf",
	.High_Shelf = "high_shelf",
}

// Carries the settings that differ between was and now over to c, leaving the rest of c alone.
config_merge :: proc(c, was, now: ^Config) {
	SIZE := [Kind]int{.Bool = size_of(bool), .F32 = size_of(f32), .EQ_Kind = size_of(dsp.EQ_Kind), .Name = size_of(Name), .Hotkey = size_of(Hotkey)}
	for key in KEYS do for i in 0 ..< SECS[key.sec].count {
		at := key.offset + uintptr(i) * SECS[key.sec].stride
		a, b := rawptr(uintptr(was) + at), rawptr(uintptr(now) + at)
		if mem.compare_ptrs(a, b, SIZE[key.kind]) != 0 do mem.copy(rawptr(uintptr(c) + at), b, SIZE[key.kind])
	}
	config_sanitize(c) // a q and a kind from different sides may not fit together
}

// Parse

// Applies every recognized key in text onto c. Bad values and lines are skipped.
// Returns whether it recognized any.
config_parse :: proc(text: string, c: ^Config) -> (found: bool) {
	sec := Sec.Root
	known := true // false inside a table voz doesn't know: its keys are skipped
	idx := 0      // entry of the current array table
	rest := text
	for len(rest) > 0 {
		line: string
		if nl := strings.index_byte(rest, '\n'); nl >= 0 {
			line, rest = rest[:nl], rest[nl + 1:]
		} else {
			line, rest = rest, ""
		}
		line = strings.trim_space(line)
		if len(line) == 0 || line[0] == '#' || line[0] == ';' do continue

		if line[0] == '[' {
			array := len(line) > 1 && line[1] == '['
			close := strings.index_byte(line, ']')
			if close < 0 do continue
			s, ok := sec_find(strings.trim_space(line[array ? 2 : 1:close]))
			if array && ok && known && s == sec {
				idx += 1
			} else {
				sec, known, idx = s, ok, 0
			}
			continue
		}

		eq := strings.index_byte(line, '=')
		if eq < 0 do continue
		k := strings.trim_space(line[:eq])
		v := strings.trim_space(line[eq + 1:])

		key_sec, key_known := sec, known
		if dot := strings.last_index_byte(k, '.'); dot >= 0 && sec == .Root {
			key_sec, key_known = sec_find(strings.trim_space(k[:dot]))
			k = strings.trim_space(k[dot + 1:])
		}
		if !key_known do continue

		if key, ok := key_find(key_sec, k); ok {
			apply(c, key, idx if key_sec == sec else 0, v, false)
			found = true
		} else if key_sec == .Root {
			if lkey, i, lok := legacy_find(k); lok {
				apply(c, lkey, i, v, true)
				found = true
			}
		}
	}
	config_sanitize(c)
	return
}

@(private)
sec_find :: proc(name: string) -> (Sec, bool) {
	for info, s in SECS do if s != .Root && info.name == name do return s, true
	return .Root, false
}

@(private)
key_find :: proc(sec: Sec, name: string) -> (^Setting, bool) {
	for &key in KEYS do if key.sec == sec && key.name == name do return &key, true
	return nil, false
}

// voz.ini names: flat, with the eq bands as eq0_hz .. eq3_db.
@(private)
legacy_find :: proc(name: string) -> (key: ^Setting, idx: int, ok: bool) {
	if len(name) > 4 && name[:2] == "eq" && name[3] == '_' && name[2] >= '0' && name[2] <= '9' {
		idx = int(name[2] - '0')
		for &k in KEYS do if k.sec == .Eq && k.legacy == name[4:] do return &k, idx, true
		return
	}
	for &k in KEYS do if k.sec != .Eq && k.legacy == name do return &k, 0, true
	return
}

@(private)
apply :: proc(c: ^Config, key: ^Setting, idx: int, raw: string, legacy: bool) {
	info := SECS[key.sec]
	if idx < 0 || idx >= info.count do return
	ptr := rawptr(uintptr(c) + key.offset + uintptr(idx) * info.stride)

	str_buf: [NAME_MAX]u8
	v, quoted := unquote(raw, str_buf[:])
	if !quoted {
		if legacy && key.kind == .Name {
			v = raw // voz.ini device names were bare, and may contain '#'
		} else if hash := strings.index_byte(v, '#'); hash >= 0 {
			v = strings.trim_space(v[:hash])
		}
	}

	switch key.kind {
	case .Bool:
		if v == "true" do (^bool)(ptr)^ = true
		if v == "false" do (^bool)(ptr)^ = false
	case .F32:
		if f, ok := strconv.parse_f32(v); ok {
			(^f32)(ptr)^ = f
		} else if i, iok := strconv.parse_int(v); iok {
			(^f32)(ptr)^ = f32(i) // 0x / 0o / 0b integers
		}
	case .Hotkey:
		if hk, ok := hotkey_parse(v); ok do (^Hotkey)(ptr)^ = hk
	case .EQ_Kind:
		for name, kind in EQ_KIND_NAMES do if name == v do (^dsp.EQ_Kind)(ptr)^ = kind
	case .Name:
		if quoted || legacy do name_set((^Name)(ptr), v)
	}
}

// Decodes the "basic" (with escapes) or 'literal' string that starts s into buf.
// quoted is false if s doesn't start with a quote or the string isn't terminated.
@(private)
unquote :: proc(s: string, buf: []u8) -> (out: string, quoted: bool) {
	if len(s) == 0 || (s[0] != '"' && s[0] != '\'') do return s, false
	if s[0] == '\'' {
		end := strings.index_byte(s[1:], '\'')
		if end < 0 do return s, false
		return s[1:1 + end], true
	}
	n := 0
	emit :: proc(buf: []u8, n: ^int, b: []u8) {
		if n^ + len(b) <= len(buf) { copy(buf[n^:], b); n^ += len(b) }
	}
	i := 1
	for i < len(s) {
		ch := s[i]
		if ch == '"' do return string(buf[:n]), true
		if ch != '\\' || i + 1 >= len(s) {
			emit(buf, &n, {ch})
			i += 1
			continue
		}
		e := s[i + 1]
		i += 2
		switch e {
		case 'n': emit(buf, &n, {'\n'})
		case 't': emit(buf, &n, {'\t'})
		case 'r': emit(buf, &n, {'\r'})
		case 'u', 'U':
			digits := e == 'u' ? 4 : 8
			if i + digits > len(s) do return s, false
			r, ok := strconv.parse_u64_of_base(s[i:i + digits], 16)
			if !ok do return s, false
			enc, l := utf8.encode_rune(rune(r))
			emit(buf, &n, enc[:l])
			i += digits
		case: emit(buf, &n, {e}) // \" \\ and anything else: the character itself
		}
	}
	return s, false
}

// Format

@(private) NOTE_COL :: 28

// Writes the whole config into buf. Returns bytes written, or -1 if buf is too small.
config_format :: proc(c: ^Config, buf: []u8) -> int {
	w := Writer{buf = buf, ok = true}
	put(&w, "# voz settings. Saved edits apply while voz runs. Changing a setting in the app rewrites\n")
	put(&w, "# this file, so comments added here aren't kept. Out-of-range values are clamped; a missing\n")
	put(&w, "# line gets its default.\n")
	for info, sec in SECS {
		for i in 0 ..< info.count {
			if sec != .Root {
				put(&w, "\n")
				if i == 0 && len(info.note) > 0 do put(&w, "# ", info.note, "\n")
				put(&w, info.count > 1 ? "[[" : "[", info.name, info.count > 1 ? "]]\n" : "]\n")
			}
			for &key in KEYS {
				if key.sec != sec do continue
				start := w.n
				put(&w, key.name, " = ")
				value(&w, rawptr(uintptr(c) + key.offset + uintptr(i) * info.stride), key.kind)
				if len(key.note) > 0 {
					for w.ok && w.n - start < NOTE_COL do put(&w, " ")
					put(&w, " # ", key.note)
				}
				put(&w, "\n")
			}
		}
	}
	return w.ok ? w.n : -1
}

@(private) Writer :: struct { buf: []u8, n: int, ok: bool }

@(private)
put :: proc(w: ^Writer, parts: ..string) {
	for s in parts {
		if w.n + len(s) > len(w.buf) { w.ok = false; return }
		copy(w.buf[w.n:], s)
		w.n += len(s)
	}
}

@(private)
value :: proc(w: ^Writer, ptr: rawptr, kind: Kind) {
	num: [32]u8
	switch kind {
	case .Bool:
		put(w, (^bool)(ptr)^ ? "true" : "false")
	case .F32:
		f := (^f32)(ptr)^
		if f == 0 do f = 0 // no "-0"
		s := strconv.write_float(num[:], f64(f), 'g', -1, 32)
		if len(s) > 0 && s[0] == '+' do s = s[1:]
		put(w, s)
	case .Hotkey:
		hk_buf: [64]u8
		put(w, "\"", hotkey_format((^Hotkey)(ptr)^, hk_buf[:]), "\"")
	case .EQ_Kind:
		put(w, "\"", EQ_KIND_NAMES[(^dsp.EQ_Kind)(ptr)^], "\"")
	case .Name:
		hex := "0123456789ABCDEF"
		put(w, "\"")
		for b in transmute([]u8)name_string((^Name)(ptr)) {
			switch {
			case b == '"':  put(w, "\\\"")
			case b == '\\': put(w, "\\\\")
			case b < 0x20 || b == 0x7F:
				esc := [6]u8{'\\', 'u', '0', '0', hex[b >> 4], hex[b & 15]}
				put(w, string(esc[:]))
			case:
				one := [1]u8{b}
				put(w, string(one[:]))
			}
		}
		put(w, "\"")
	}
}

// Clamp to ranges the DSP is designed for, so a hand-edited file can't produce NaNs.
config_sanitize :: proc "contextless" (c: ^Config) {
	p := &c.params
	fix :: proc "contextless" (x: ^f32, lo, hi, def: f32) {
		if !(x^ == x^) do x^ = def // NaN
		x^ = clamp(x^, lo, hi)
	}
	nyq := f32(dsp.SAMPLE_RATE) * 0.45
	fix(&p.input_gain_db,   -24, 24, 0)
	fix(&p.ns_strength,       0, 1, 1)
	fix(&p.gate_voice_thresh, 0.05, 0.95, 0.5)
	fix(&p.highpass_hz,      20, 400, 80)
	fix(&p.gate_thresh_db,  -90, 0, -45)
	fix(&p.gate_floor_db,   -90, 0, -60)
	fix(&p.gate_attack_ms,    0, 100, 1)
	fix(&p.gate_hold_ms,      0, 1000, 80)
	fix(&p.gate_release_ms,   0, 2000, 120)
	for &b in p.eq {
		if u8(b.kind) > u8(max(dsp.EQ_Kind)) do b.kind = .Off
		fix(&b.freq_hz, 20, nyq, 1000)
		// A shelf's q is its slope: much over 1 and the filter design takes the root of a negative number.
		fix(&b.q,     0.1, b.kind == .Low_Shelf || b.kind == .High_Shelf ? 1 : 10, 1)
		fix(&b.gain_db, -24, 24, 0)
	}
	fix(&p.comp_thresh_db,  -60, 0, -20)
	fix(&p.comp_ratio,        1, 20, 3)
	fix(&p.comp_attack_ms,    0, 200, 5)
	fix(&p.comp_release_ms,   0, 2000, 120)
	fix(&p.comp_makeup_db,    0, 24, 4)
	fix(&p.output_gain_db,  -24, 24, 0)
	fix(&p.limiter_ceiling_db, -12, 0, -1)
	fix(&c.monitor.volume_db, dsp.MONITOR_DB_MIN, dsp.MONITOR_DB_MAX, dsp.MONITOR_DB_DEFAULT)
}
