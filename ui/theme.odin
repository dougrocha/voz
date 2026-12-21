package voz_ui

import v "veil:ui"

Color :: v.Color

// voz's own colors: neutral greys, with green, amber and red only where they mean something.
Palette :: struct {
	bg, card, card_line:                      Color,
	ctrl, ctrl_hover, ctrl_press:             Color,
	popup, popup_line:                        Color,
	text, sub, faint, disabled:               Color,
	accent, accent_hover, on_accent:          Color,
	knob, track, meter_bg:                    Color,
	green, red, amber:                        Color,
	mute, on_amber, close_hover, shadow:      Color, // mute: red deep enough for white text
}

@(private, rodata)
DARK := Palette{
	bg = {14, 15, 18, 255}, card = {23, 25, 29, 255}, card_line = {31, 34, 39, 255},
	ctrl = {35, 38, 44, 255}, ctrl_hover = {43, 47, 54, 255}, ctrl_press = {30, 33, 38, 255},
	popup = {36, 39, 45, 255}, popup_line = {66, 70, 80, 255},
	text = {237, 238, 240, 255}, sub = {160, 165, 174, 255}, faint = {107, 112, 122, 255}, disabled = {100, 104, 113, 255},
	accent = {228, 229, 226, 255}, accent_hover = {250, 250, 248, 255}, on_accent = {17, 18, 21, 255},
	knob = {242, 242, 245, 255}, track = {58, 62, 71, 255}, meter_bg = {11, 12, 14, 255},
	green = {91, 228, 155, 255}, red = {239, 68, 68, 255}, amber = {255, 181, 71, 255},
	mute = {200, 40, 40, 255}, on_amber = {24, 20, 12, 255}, close_hover = {229, 56, 76, 255}, shadow = {0, 0, 0, 128},
}

@(private, rodata)
LIGHT := Palette{
	bg = {240, 240, 243, 255}, card = {255, 255, 255, 255}, card_line = {228, 229, 234, 255},
	ctrl = {238, 239, 242, 255}, ctrl_hover = {229, 230, 235, 255}, ctrl_press = {221, 222, 228, 255},
	popup = {255, 255, 255, 255}, popup_line = {215, 217, 223, 255},
	text = {22, 23, 26, 255}, sub = {92, 97, 107, 255}, faint = {142, 147, 156, 255}, disabled = {160, 164, 172, 255},
	accent = {46, 47, 52, 255}, accent_hover = {70, 72, 78, 255}, on_accent = {255, 255, 255, 255},
	knob = {255, 255, 255, 255}, track = {222, 224, 229, 255}, meter_bg = {236, 237, 240, 255},
	green = {24, 168, 102, 255}, red = {220, 38, 38, 255}, amber = {166, 102, 0, 255}, // dark enough to read as text on white
	mute = {220, 38, 38, 255}, on_amber = {255, 255, 255, 255}, close_hover = {229, 56, 76, 255}, shadow = {0, 0, 0, 40},
}

@(private)
pal :: proc(c: ^v.Context) -> ^Palette { return c.theme.dark ? &DARK : &LIGHT }

@(private, rodata) SMALL        := v.Text_Style{size = 10.5, weight = 400, line_height = 14, tabular = true}
@(private, rodata) SMALL_STRONG := v.Text_Style{size = 10.5, weight = 600, line_height = 14, tabular = true}

// veil's theme with voz's colors and sizes, so its widgets and voz's own look like one set.
theme_make :: proc(dark: bool, reduce_motion := false) -> v.Theme {
	p := dark ? DARK : LIGHT
	t := v.theme_make(dark, p.accent, {speed = 1, disabled = reduce_motion})
	c := &t.colors
	c.window, c.pane, c.pane_border = p.bg, p.card, p.card_line
	c.popup, c.popup_border, c.divider = p.popup, p.popup_line, p.card_line
	c.icon, c.icon_dim = p.sub, p.faint
	c.control, c.control_hover, c.control_down = p.ctrl, p.ctrl_hover, p.ctrl_press
	c.control_border = v.color_alpha(p.text, 0.07)
	c.hover, c.down = v.color_alpha(p.text, 0.08), v.color_alpha(p.text, 0.12)
	c.selected = dark ? p.ctrl : v.color_mix(p.bg, p.text, 0.08)
	c.selected_border = v.color_alpha(p.text, 0.12)
	c.text, c.text_strong, c.text_muted, c.text_faint = p.text, p.text, p.sub, p.faint
	c.accent, c.accent_hover, c.accent_down = p.accent, p.accent_hover, v.color_mix(p.accent, p.bg, 0.12)
	c.on_accent, c.accent_text, c.focus_ring = p.on_accent, p.text, p.text
	c.warning, c.success, c.danger_text = p.amber, p.green, p.red
	c.close_hover, c.close_down = p.close_hover, v.color_alpha(p.close_hover, 0.85)

	t.text[.Body]    = {size = 14, weight = 400, line_height = 20}
	t.text[.Strong]  = {size = 14, weight = 600, line_height = 20}
	t.text[.Caption] = {size = 12, weight = 400, line_height = 16}
	t.text[.Title]   = {size = 16, weight = 600, line_height = 22}
	t.metrics.title_bar_height = HEADER
	t.metrics.control_height = 32
	t.metrics.control_radius = 5
	t.metrics.popup_radius = 8
	return t
}
