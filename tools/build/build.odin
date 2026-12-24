package build

import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// Builds voz with veil, the UI engine it draws with. Finds a veil checkout, takes the commit named
// below from it, and passes Odin the flags veil needs. Run from anywhere:
//
//	odin run tools/build -- <verb>

VEIL_COMMIT :: "bf9b808a425a46f0f0a27c5df9931a934aeda96b"
VEIL_URL    :: "https://github.com/dougrocha/veil"
VMA_VERSION :: "v3.3.0"
VMA_LIB     :: "vma_windows_x86_64.lib"
VMA_SHA256  :: "880904ac62d6c61500f04445c4b5e682bd12cf80b9dbe690a9d2e902e5747778"

// veil links VMA against the C runtime DLLs; voz uses the static runtime, so this line goes.
VMA_DYNAMIC_RUNTIME :: `@(extra_linker_flags="/NODEFAULTLIB:libcmt /NODEFAULTLIB:libucrt")`

ROOT :: #directory + "../.."

usage :: proc() {
	fmt.eprintln("usage: odin run tools/build -- <verb> [args]")
	fmt.eprintln("  build            debug build: build/voz-debug.exe")
	fmt.eprintln("  run [args]       build, then run it")
	fmt.eprintln("  release          optimized voz.exe, the one that can start with Windows")
	fmt.eprintln("  test             all tests, and that voz and every tool compile")
	fmt.eprintln("  snapshot <dir> [scale]   draw every page to PNGs")
	fmt.eprintln("  bench [args]     time the DSP chain and startup")
	fmt.eprintln("veil: the checkout in VOZ_VEIL as it is, else commit", VEIL_COMMIT, "from ../veil")
}

path :: proc(parts: ..string) -> string {
	joined := strings.join(parts, "/", context.temp_allocator)
	cleaned, _ := os.clean_path(joined, context.temp_allocator)
	slashed, _ := strings.replace_all(cleaned, "\\", "/", context.temp_allocator)
	return slashed
}

// Runs every command at once, then prints what each said. The ones that failed come last, where
// check.sh's short tail of the log shows them.
run_together :: proc(commands: [][]string) -> bool {
	Job :: struct { process: os.Process, log: string, err: os.Error, passed: bool }
	jobs := make([]Job, len(commands), context.temp_allocator)
	os.make_directory_all(path(ROOT, "build/logs"))
	for command, i in commands {
		job := &jobs[i]
		job.log = path(ROOT, fmt.tprintf("build/logs/%d.log", i))
		log: ^os.File
		log, job.err = os.open(job.log, {.Write, .Create, .Trunc, .Inheritable}) // or the command says nothing
		if job.err != nil do continue
		job.process, job.err = os.process_start({working_dir = path(ROOT), command = command, stdout = log, stderr = log})
		os.close(log)
	}
	all := true
	for &job in jobs {
		if job.err == nil {
			state: os.Process_State
			state, job.err = os.process_wait(job.process)
			job.passed = job.err == nil && state.exit_code == 0
		}
		all &= job.passed
	}
	for passed in ([]bool{true, false}) do for job, i in jobs do if job.passed == passed {
		fmt.println(">", strings.join(commands[i], " ", context.temp_allocator))
		if job.err != nil {
			fmt.println("couldn't run it:", job.err)
			continue
		}
		said, err := os.read_entire_file(job.log, context.temp_allocator)
		fmt.print(string(said))
		if err != nil do fmt.println("couldn't read what it said:", err)
		if !passed do fmt.println("failed")
	}
	return all
}
run :: proc(command: ..string) -> bool {
	fmt.println(">", strings.join(command, " ", context.temp_allocator))
	p, err := os.process_start({working_dir = path(ROOT), command = command, stdin = os.stdin, stdout = os.stdout, stderr = os.stderr})
	if err != nil {
		fmt.eprintln("couldn't start", command[0], err)
		return false
	}
	state, wait_err := os.process_wait(p)
	return wait_err == nil && state.exit_code == 0
}

git_dir :: proc() -> string {
	state, out, _, err := os.process_exec({command = {"git", "-C", ROOT, "rev-parse", "--path-format=absolute", "--git-common-dir"}}, context.temp_allocator)
	if err != nil || state.exit_code != 0 do return path(ROOT, "build") // not a clone
	return path(strings.trim_space(string(out)))
}

// VOZ_VEIL is used as it stands, for working on veil and voz together. Otherwise a copy of the
// pinned commit, so the build doesn't depend on what the checkout has out.
veil_find :: proc() -> (dir: string, ok: bool) {
	if own := os.get_env("VOZ_VEIL", context.temp_allocator); own != "" do return path(own), true
	dir = path(ROOT, "build/veil", VEIL_COMMIT[:12])
	if os.is_dir(dir) do return dir, true

	checkout := path(git_dir(), "../../veil")
	if !os.is_dir(path(checkout, "src")) {
		fmt.eprintfln("voz draws with veil, and there is no checkout at %s. Get it with:\n  git clone %s %s", checkout, VEIL_URL, checkout)
		return
	}
	partial := path(ROOT, "build/veil/partial")
	archive := path(ROOT, "build/veil/veil.tar")
	os.remove_all(partial)
	os.make_directory_all(partial)
	defer os.remove(archive)
	if !run("git", "-C", checkout, "archive", "--format=tar", "-o", archive, VEIL_COMMIT, "src", "shared/odin-vma") {
		fmt.eprintfln("%s doesn't have commit %s; fetch it there first", checkout, VEIL_COMMIT)
		return
	}
	tar := path(os.get_env("SystemRoot", context.temp_allocator), "System32/tar.exe") // Git's tar reads C: as a host
	run(tar, "-x", "-f", archive, "-C", partial) or_return
	return dir, os.rename(partial, dir) == nil
}

// build/shared: veil's VMA bindings without the DLL runtime flags, beside the static library.
shared_gather :: proc(veil: string) -> bool {
	from := path(veil, "shared/odin-vma")
	to := path(ROOT, "build/shared/odin-vma")
	recipe, _ := os.read_entire_file(path(from, "premake5.lua"), context.temp_allocator)
	bindings, err := os.read_entire_file(path(from, "vma.odin"), context.temp_allocator)
	if err != nil || !strings.contains(string(recipe), `VMA_VERSION = "` + VMA_VERSION + `"`) {
		fmt.eprintfln("%s isn't for Vulkan Memory Allocator %s: rebuild vendor/vma to match", from, VMA_VERSION)
		return false
	}
	lib, lib_err := os.read_entire_file(path(ROOT, "vendor/vma", VMA_LIB), context.temp_allocator)
	sum := lib_err == nil ? string(hex.encode(hash.hash_bytes(.SHA256, lib, context.temp_allocator), context.temp_allocator)) : "missing"
	if sum != VMA_SHA256 {
		fmt.eprintfln("vendor/vma/%s isn't the pinned %s build: %s, expected %s", VMA_LIB, VMA_VERSION, sum, VMA_SHA256)
		return false
	}
	os.make_directory_all(to)
	static, _ := strings.replace_all(string(bindings), VMA_DYNAMIC_RUNTIME, "", context.temp_allocator)
	return os.write_entire_file(path(to, "vma.odin"), static) == nil && os.write_entire_file(path(to, VMA_LIB), lib) == nil
}

// The noise suppression library, built once for every worktree: the repository keeps each build
// under a hash of the files it was made from.
rnnoise_build :: proc() -> bool {
	lib := path(ROOT, "vendor/rnnoise/rnnoise.lib")
	key, hashed := rnnoise_key()
	if !hashed do return false
	shelf := path(git_dir(), "rnnoise")
	kept := path(shelf, fmt.tprintf("%s.lib", key))
	if ours, err := os.read_entire_file(kept, context.temp_allocator); err == nil {
		here, here_err := os.read_entire_file(lib, context.temp_allocator)
		return here_err == nil && string(here) == string(ours) || os.write_entire_file(lib, ours) == nil
	}

	bat, _ := strings.replace_all(path(ROOT, "vendor/rnnoise/build_rnnoise.bat"), "/", "\\", context.temp_allocator)
	run("cmd", "/c", bat) or_return
	built, err := os.read_entire_file(lib, context.temp_allocator)
	if err != nil do return false
	// A file edited during the build would leave this under the wrong hash, for every worktree.
	if after, still := rnnoise_key(); !still || after != key {
		fmt.eprintln("vendor/rnnoise changed while it was being built, run it again")
		return false
	}
	// Renamed into place, so another worktree never sees half of it. Not keeping it only costs time.
	os.make_directory_all(shelf)
	partial := path(shelf, fmt.tprintf("%s.%d.partial", key, os.get_pid()))
	if os.write_entire_file(partial, built) != nil || os.rename(partial, kept) != nil {
		os.remove(partial)
		fmt.eprintln("couldn't keep rnnoise.lib for other worktrees in", shelf)
	}
	return true
}

// Of the name and contents of every file the library is made from.
rnnoise_key :: proc() -> (key: string, ok: bool) {
	all := strings.builder_make(context.temp_allocator)
	add :: proc(all: ^strings.Builder, dir: string) -> bool {
		files, err := os.read_all_directory_by_path(path(ROOT, dir), context.temp_allocator)
		if err != nil do return false
		slice.sort_by(files, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
		for file in files {
			name := path(dir, file.name)
			if file.type == .Directory {
				add(all, name) or_return
			} else if strings.has_suffix(name, ".c") || strings.has_suffix(name, ".h") || strings.has_suffix(name, ".bat") {
				data, read_err := os.read_entire_file(path(ROOT, name), context.temp_allocator)
				if read_err != nil do return false
				fmt.sbprintf(all, "%s %d\n", name, len(data))
				strings.write_bytes(all, data)
			}
		}
		return true
	}
	if !add(&all, "vendor/rnnoise") {
		fmt.eprintln("couldn't read vendor/rnnoise")
		return
	}
	return string(hex.encode(hash.hash_string(.SHA256, strings.to_string(all), context.temp_allocator), context.temp_allocator)), true
}

main :: proc() {
	if len(os.args) < 2 {
		usage()
		os.exit(2)
	}
	verb, rest := os.args[1], os.args[2:]
	veil, found := veil_find()
	if !found || !shared_gather(veil) || !rnnoise_build() do os.exit(1)

	flags := []string{
		fmt.tprintf("-collection:veil=%s/src", veil),
		fmt.tprintf("-collection:shared=%s", path(ROOT, "build/shared")),
		"-custom-attribute:shader_shared", "-ignore-unused-defineables",
	}
	odin_command :: proc(verb, pkg, out: string, flags: []string, more: ..string) -> []string {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, "odin", verb, pkg)
		if out != "" do append(&command, fmt.tprintf("-out:%s", path(ROOT, out)))
		append(&command, ..flags)
		append(&command, ..more)
		return command[:]
	}
	odin :: proc(verb, pkg, out: string, flags: []string, more: ..string) -> bool {
		return run(..odin_command(verb, pkg, out, flags, ..more))
	}
	start :: proc(exe: string, args: []string) -> bool {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, path(ROOT, exe))
		append(&command, ..args)
		return run(..command[:])
	}

	RES :: "-resource:ui/resources.rc"
	NO_LAYERS :: "-define:VEIL_VALIDATION=false"
	ok := false
	switch verb {
	case "build":
		ok = odin("build", ".", "build/voz-debug.exe", flags, "-debug", "-subsystem:windows", RES)
	case "run":
		ok = odin("build", ".", "build/voz-debug.exe", flags, "-debug", "-subsystem:windows", RES) && start("build/voz-debug.exe", rest)
	case "release":
		ok = odin("build", ".", "voz.exe", flags, "-o:speed", "-subsystem:windows", RES, NO_LAYERS, "-define:VOZ_SHIP=true")
	case "test":
		TESTS := [][2]string{{"tests", "build/tests.exe"}, {"tests/ui", "build/tests-ui.exe"}}
		commands := make([dynamic][]string, context.temp_allocator)
		for test in TESTS do append(&commands, odin_command("build", test[0], test[1], flags, "-build-mode:test"))
		// No test imports main.odin, and only a ship build has the release-only code.
		append(&commands, odin_command("check", path(ROOT, "."), "", flags, "-debug"))
		append(&commands, odin_command("check", path(ROOT, "."), "", flags, NO_LAYERS, "-define:VOZ_SHIP=true"))
		tools, err := os.read_all_directory_by_path(path(ROOT, "tools"), context.temp_allocator)
		for tool in tools do if tool.type == .Directory do append(&commands, odin_command("check", path(ROOT, "tools", tool.name), "", flags))
		if err != nil {
			fmt.eprintln("couldn't list tools:", err)
			break
		}
		if !run_together(commands[:]) do break
		// One at a time, once the compilers are done: some tests measure time.
		ok = true
		for test in TESTS do ok &= start(test[1], nil)
	case "snapshot":
		if len(rest) == 0 do break
		ok = odin("build", "tools/snapshot", "build/snapshot.exe", flags) && start("build/snapshot.exe", rest)
	case "bench":
		ok = odin("build", "tools/bench", "build/bench.exe", flags, "-o:speed", NO_LAYERS) && start("build/bench.exe", rest)
	case:
		usage()
		os.exit(2)
	}
	if !ok do os.exit(1)
}
