#+build linux, darwin
package config

import "core:c/libc"
import "core:os"
import "core:sys/posix"

// File IO through POSIX directly: core:os allocates a File per open, and saves happen after
// startup, where debug builds forbid allocation. Paths are UTF-8, NUL terminated.

PATH_MAX :: 1024

Path :: [PATH_MAX]u8

// <config dir>/voz/voz.toml, where the config dir is the OS's own place for settings:
//   Linux: $XDG_CONFIG_HOME, else ~/.config        macOS: ~/Library/Application Support
// Creates the directory. Returns false if it can't be resolved or the path doesn't fit.
// Call at startup: os.user_config_dir allocates (from the temp allocator here).
config_path :: proc(out: ^Path) -> bool {
	base, err := os.user_config_dir(context.temp_allocator)
	if err != nil || len(base) == 0 do return false
	defer free_all(context.temp_allocator)

	n := 0
	put :: proc(out: ^Path, n: ^int, s: string) -> bool {
		if n^ + len(s) >= PATH_MAX do return false
		copy(out[n^:], s)
		n^ += len(s)
		return true
	}
	ok := put(out, &n, base)
	ok &= put(out, &n, "/voz")
	if !ok do return false
	out[n] = 0
	posix.mkdir(cstring(&out[0]), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}) // fails harmlessly if it exists
	ok &= put(out, &n, "/voz.toml")
	out[n] = 0
	return ok
}

// Applies the file at path onto out, with no migration. ok is false if it is missing or
// unreadable; found is false if nothing in it was a setting.
config_read :: proc(path: ^Path, out: ^Config) -> (ok, found: bool) {
	fd := posix.open(cstring(&path[0]), {})
	if fd < 0 do return
	defer posix.close(fd)

	buf: [MAX_FILE]u8
	got := posix.read(fd, &buf[0], MAX_FILE)
	if got < 0 || got == MAX_FILE do return
	return true, config_parse(string(buf[:got]), out)
}

// True only when there is no file at path, not when there is one that can't be opened.
config_missing :: proc(path: ^Path) -> bool {
	st: posix.stat_t
	return posix.stat(cstring(&path[0]), &st) != .OK && posix.errno() == .ENOENT
}

// Writes voz.toml.tmp then renames over voz.toml, so a crash never leaves a torn file.
config_save :: proc(path: ^Path, c: ^Config) -> bool {
	buf: [MAX_FILE]u8
	n := config_format(c, buf[:])
	tmp, fits := path_tmp(path)
	if n < 0 || !fits do return false

	fd := posix.open(cstring(&tmp[0]), {.WRONLY, .CREAT, .TRUNC}, posix.mode_t{.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd < 0 do return false
	wrote := posix.write(fd, &buf[0], uint(n))
	flushed := posix.fsync(fd) == .OK // or a power cut can leave the renamed file empty
	posix.close(fd)
	if int(wrote) != n || !flushed do return false
	return libc.rename(cstring(&tmp[0]), cstring(&path[0])) == 0
}
