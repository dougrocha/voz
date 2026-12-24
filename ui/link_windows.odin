package voz_ui

import "core:mem"
import "core:sync"
import win "core:sys/windows"

import "../audio"
import "../config"
import "../shared"

// voz runs as two processes. The first owns audio, the tray, shortcuts and settings, and stays at a
// few MB. The second is the window, started only while one is wanted: a GPU driver takes a couple of
// hundred MB and never leaves a process that loaded it. If the window crashes, your mic goes on.
//
// They share one block of memory, the Link. Each fact in it belongs to one process; the other looks it
// up when it needs it, or when a message says it changed, and keeps no copy to go by. The first owns
// state, the window owns live. What you change in the window comes back as an Edit (WM_COPYDATA).

Link :: struct {
	host:   win.HWND,       // the first process's hidden window
	seq:    u32,            // atomic; odd while state is being written
	state:  State,
	meters: shared.Meters,
	live:   Live,
	// The window's own, kept here so it reopens as you left it.
	page:      Page,
	placed:    bool,
	corner:    [2]i32,
}

// What the running window says about itself. Wiped when its process ends, however it ended.
Live :: struct {
	window:    win.HWND, // atomic; nil until it has opened
	recording: bool,     // atomic; the panel is waiting for a shortcut, so the global ones must be off
}

// Everything the window shows, as plain data: it is copied between processes, so no pointers.
State :: struct {
	cfg:          config.Config,
	devices:      audio.Device_List,
	status:       Line,
	status_kind:  Status_Kind,
	notice:       Line, // a warning shown while audio is fine, e.g. a shortcut that is taken
	monitor_text: Line, // why the monitor isn't playing
	monitor_kind: Status_Kind,
	hotkey_taken: [config.Hotkey_Action]bool,
	muted:        bool, // the Mute switch. Not saved; on at start only when the config file can't be used.
	ptt_on:       bool, // push-to-talk is bound and registered
	ptt_held:     bool, // its key is down
	visible:      bool, // wanted on screen
	front:        u32,  // counts requests to show it, so one while it's open brings it forward
}

Line :: struct { len: u8, buf: [160]u8 }

@(private) line_set  :: proc(l: ^Line, s: string) { l.len = u8(copy(l.buf[:], s)) }
@(private) line_text :: proc(l: ^Line) -> string { return string(l.buf[:l.len]) }

// What the user did in the window this frame. Settings go as before and after, so a change made in
// the first process meanwhile (a shortcut, the tray menu, the config file) isn't undone by an old copy.
@(private)
Edit :: struct {
	was, now:             config.Config,
	was_muted, now_muted: bool,
	open_config:          bool, // show the config file
	hide, close:          bool,
}

@(private) EDIT_TAG         :: 0x564F5A31 // WM_COPYDATA from us
@(private) WINDOW_ARG       :: "--window "
@(private) WM_APP_STATE     :: win.WM_APP + 5 // to the window: wake up and look at the state
@(private) WM_APP_VIEW_GONE :: win.WM_APP + 6 // to the host: the window process ended
@(private) WM_APP_RECORDING :: win.WM_APP + 7 // to the host: look at live.recording

// Missing from core:sys/windows.
@(private) SMTO_ABORTIFHUNG      :: 0x0002
@(private) JOB_EXTENDED_LIMITS   :: 9
@(private) JOB_KILL_ON_JOB_CLOSE :: 0x2000
@(private)
Job_Limits :: struct {
	process_time, job_time: i64,
	flags:                  u32,
	min_set, max_set:       uint,
	active:                 u32,
	affinity:               uint,
	priority, scheduling:   u32,
	io:                     [6]u64,
	process_memory, job_memory, peak_process, peak_job: uint,
}
#assert(size_of(Job_Limits) == 144)

foreign import kernel32 "system:Kernel32.lib"
@(private, default_calling_convention = "system")
foreign kernel32 {
	CreateJobObjectW         :: proc(attrs: rawptr, name: win.wstring) -> win.HANDLE ---
	SetInformationJobObject  :: proc(job: win.HANDLE, class: i32, info: rawptr, size: u32) -> win.BOOL ---
	AssignProcessToJobObject :: proc(job, process: win.HANDLE) -> win.BOOL ---
	UnregisterWait           :: proc(wait: win.HANDLE) -> win.BOOL ---
}
foreign import user32 "system:User32.lib"
@(private, default_calling_convention = "system")
foreign user32 {
	AllowSetForegroundWindow :: proc(pid: u32) -> win.BOOL ---
}

// The host side.

// Call first: the engine writes its meters into the link.
link_make :: proc(app: ^App) -> bool {
	sa := win.SECURITY_ATTRIBUTES{nLength = size_of(win.SECURITY_ATTRIBUTES), bInheritHandle = true} // the window process inherits it
	app.link_handle = win.CreateFileMappingW(win.INVALID_HANDLE_VALUE, &sa, win.PAGE_READWRITE, 0, size_of(Link), nil)
	if app.link_handle == nil do return false
	app.link = (^Link)(win.MapViewOfFile(app.link_handle, win.FILE_MAP_WRITE | win.FILE_MAP_READ, 0, 0, size_of(Link)))
	return app.link != nil
}

// Something the window shows changed.
@(private)
repaint :: proc(app: ^App) {
	if app.view_process == nil do return
	app.state.ptt_on = ptt_mode(app)
	l := app.link
	sync.atomic_add(&l.seq, 1)
	l.state = app.state
	sync.atomic_add(&l.seq, 1)
	if w := sync.atomic_load(&l.live.window); w != nil do win.PostMessageW(w, WM_APP_STATE, 0, 0)
}

@(private)
view_start :: proc(app: ^App) -> bool {
	if app.job == nil { // the window never outlives voz, however voz ends
		app.job = CreateJobObjectW(nil, nil)
		limits := Job_Limits{flags = JOB_KILL_ON_JOB_CLOSE}
		SetInformationJobObject(app.job, JOB_EXTENDED_LIMITS, &limits, size_of(limits))
	}
	exe: [win.MAX_PATH + 1]u16
	n := win.GetModuleFileNameW(nil, &exe[0], win.MAX_PATH)
	if n == 0 || n >= win.MAX_PATH do return false
	cmd: [64]u16
	i := 0
	for c in transmute([]u8)string("voz " + WINDOW_ARG) { cmd[i] = u16(c); i += 1 }
	hex := "0123456789abcdef"
	for shift := 28; shift >= 0; shift -= 4 { // handles fit 32 bits
		cmd[i] = u16(hex[(uintptr(app.link_handle) >> uint(shift)) & 15])
		i += 1
	}
	si := win.STARTUPINFOW{cb = size_of(win.STARTUPINFOW)}
	pi: win.PROCESS_INFORMATION
	app.link.host = app.hwnd
	if !win.CreateProcessW(win.wstring(&exe[0]), win.wstring(&cmd[0]), nil, nil, true, win.CREATE_SUSPENDED, nil, nil, &si, &pi) do return false
	app.view_process, app.view_pid = pi.hProcess, pi.dwProcessId
	repaint(app) // the state is there before it looks
	AssignProcessToJobObject(app.job, pi.hProcess)
	AllowSetForegroundWindow(pi.dwProcessId) // the click that asked for the window was ours to pass on
	gone :: proc "system" (hwnd: win.PVOID, timed_out: win.BOOLEAN) { win.PostMessageW(win.HWND(hwnd), WM_APP_VIEW_GONE, 0, 0) }
	win.RegisterWaitForSingleObject(&app.view_wait, pi.hProcess, gone, app.hwnd, win.INFINITE, win.WT_EXECUTEONLYONCE)
	win.ResumeThread(pi.hThread)
	win.CloseHandle(pi.hThread)
	return true
}

// The window process ended: it had been hidden a while, couldn't open, or crashed.
@(private)
view_gone :: proc(app: ^App) {
	if app.view_process == nil do return
	code: win.DWORD
	win.GetExitCodeProcess(app.view_process, &code)
	opened := app.link.live.window != nil
	app.link.live = {}
	UnregisterWait(app.view_wait)
	win.CloseHandle(app.view_process)
	app.view_process, app.view_wait, app.view_pid = nil, nil, 0
	hotkeys_sync(app)
	if !app.visible do return
	if code == 0 && view_start(app) do return // asked for again just as it was leaving
	app.visible = false
	health_timer(app)
	if !opened || code == 0 do view_failed()
}

@(private)
view_failed :: proc() {
	win.MessageBoxW(nil, "Couldn't open the window: it needs a graphics driver with Vulkan 1.3.\n\nYour mic is still being processed, and voz stays in the tray.", "voz", win.MB_ICONWARNING)
}

// The window is up where the user can see it. Windows knows best whether it is minimized.
@(private)
window_shown :: proc(app: ^App) -> bool {
	return app.visible && !win.IsIconic(sync.atomic_load(&app.link.live.window))
}

// For a second launch: has the voz already running show its window. Windows lets the process you just
// started come to the front, so that right goes along with the request.
show_running :: proc() {
	h := win.FindWindowW("voz", nil)
	if h == nil do return
	foreground_pass(h)
	win.PostMessageW(h, WM_APP_SHOW, 0, 0)
}

// Lets the process behind hwnd come to the front. Windows heeds only the one the user is working in.
@(private)
foreground_pass :: proc(hwnd: win.HWND) {
	pid: win.DWORD
	win.GetWindowThreadProcessId(hwnd, &pid)
	AllowSetForegroundWindow(pid)
}

// WM_COPYDATA: an Edit, if it is from our window.
@(private)
edit_from :: proc(app: ^App, from: win.HWND, lp: win.LPARAM) -> (e: Edit, ok: bool) {
	data := (^win.COPYDATASTRUCT)(rawptr(uintptr(lp)))
	pid: win.DWORD
	win.GetWindowThreadProcessId(from, &pid)
	if data == nil || app.view_pid == 0 || pid != app.view_pid || data.dwData != EDIT_TAG || data.cbData != size_of(Edit) do return
	mem.copy(&e, data.lpData, size_of(Edit))
	return e, true
}

// The window side.

// The handle after --window, in the process that shows it.
window_link :: proc() -> (handle: win.HANDLE, ok: bool) {
	rest := arg_find(WINDOW_ARG) or_return
	value: uintptr
	for c in rest {
		switch c {
		case '0' ..= '9': value = value << 4 | uintptr(c - '0')
		case 'a' ..= 'f': value = value << 4 | uintptr(c - 'a' + 10)
		case: return
		}
	}
	return win.HANDLE(value), true
}

@(private)
link_open :: proc(handle: win.HANDLE) -> ^Link {
	return (^Link)(win.MapViewOfFile(handle, win.FILE_MAP_WRITE | win.FILE_MAP_READ, 0, 0, size_of(Link)))
}

// Copies the state when it changed since seen.
@(private)
state_pull :: proc(l: ^Link, s: ^State, seen: ^u32) -> bool {
	for {
		before := sync.atomic_load(&l.seq)
		if before == seen^ do return false
		if before & 1 == 0 {
			s^ = l.state
			sync.atomic_thread_fence(.Seq_Cst)
			if sync.atomic_load(&l.seq) == before {
				seen^ = before
				return true
			}
		}
		sync.cpu_relax()
	}
}

// Returns once voz has acted on it, or after 5 s if it is stuck.
@(private)
edit_send :: proc(l: ^Link, from: rawptr, e: ^Edit) {
	data := win.COPYDATASTRUCT{dwData = EDIT_TAG, cbData = size_of(Edit), lpData = e}
	win.SendMessageTimeoutW(l.host, win.WM_COPYDATA, win.WPARAM(uintptr(from)), win.LPARAM(uintptr(&data)), SMTO_ABORTIFHUNG, 5000, nil)
}
