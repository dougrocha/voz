package main

import "core:mem"
_ :: mem // used only in debug builds
import win "core:sys/windows"

import "audio"
import "config"
import "shared"
import "ui"

// All long-lived state is global and fixed-size. Nothing is heap allocated after init;
// only the window process does that.
g_exchange: shared.Param_Exchange
g_engine:   audio.Engine
g_app:      ui.App

foreign import kernel32 "system:Kernel32.lib"
@(default_calling_convention = "system")
foreign kernel32 {
	CreateMutexW :: proc(attrs: rawptr, initial_owner: win.BOOL, name: win.wstring) -> win.HANDLE ---
}

main :: proc() {
	if link, ok := ui.window_link(); ok do win.ExitProcess(u32(ui.view_run(link)))

	CreateMutexW(nil, false, "Local\\voz.single-instance")
	if win.GetLastError() == win.ERROR_ALREADY_EXISTS {
		ui.show_running()
		return
	}

	g_app.cfg = config.config_default()
	load := config.Load.Missing
	if config.config_path(&g_app.cfg_path) do load = config.config_load(&g_app.cfg_path, &g_app.cfg)
	// A config file that can't be used may have bound push to talk: defaults alone would open the mic.
	g_app.muted = load == .Unusable

	shared.exchange_init(&g_exchange, g_app.cfg.params)
	g_app.exchange = &g_exchange
	g_app.engine   = &g_engine
	g_engine.ui_notify = notify_device_lost

	if !ui.link_make(&g_app) {
		win.MessageBoxW(nil, "Out of memory.", "voz", win.MB_ICONERROR)
		return
	}
	if !audio.engine_init(&g_engine, &g_exchange, &g_app.link.meters) {
		win.MessageBoxW(nil, "Couldn't initialize WASAPI.", "voz", win.MB_ICONERROR)
		return
	}

	// Debug builds enforce the zero-heap rule: any Odin allocation from here on panics.
	when ODIN_DEBUG {
		context.allocator      = mem.panic_allocator()
		context.temp_allocator = mem.panic_allocator()
	}

	show := load == .Unusable || !ui.launched_to_tray() && (load == .Missing || !g_app.cfg.start_minimized)
	if !ui.ui_init(&g_app, show) {
		win.MessageBoxW(nil, "Couldn't create the window.", "voz", win.MB_ICONERROR)
		return
	}
	code := ui.ui_run(&g_app)
	ui.ui_shutdown(&g_app) // stops audio, flushes a pending save
	audio.engine_shutdown(&g_engine)
	win.ExitProcess(u32(code))
}

// From the miniaudio notification thread to the UI thread. hwnd is set before the device starts.
notify_device_lost :: proc "c" () {
	win.PostMessageW(g_app.hwnd, ui.WM_APP_DEVICE_LOST, 0, 0)
}
