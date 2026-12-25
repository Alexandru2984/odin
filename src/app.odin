package main

import "core:strings"
import "core:sync"
import "core:time"

// ---------------------------------------------------------------------------
// Full-screen applications
//
// The games and `top` own the whole screen and keyboard while they run, the
// way the editor does — but unlike the editor, some of them have to move when
// nobody is typing. A snake that only advances on a keystroke is not a game.
//
// So an app may ask for a tick. The executor thread, which owns every piece of
// session state an app touches, waits for input with a deadline instead of
// indefinitely while a ticking app is open, and calls app_tick when the
// deadline passes. No extra thread, no lock: the app lives entirely on the
// thread that already runs this session's commands.
//
// While an app is open the session is "full-screen": broadcast notices are
// held back instead of being drawn across the game, and are printed when the
// app closes. The prompt is likewise suppressed.
// ---------------------------------------------------------------------------

App_Kind :: enum {
	None,
	Snake,
	Mines,
	Typer,
	Top,
}

App_Key :: enum {
	None,
	Up,
	Down,
	Left,
	Right,
	Enter,
	Space,
	Backspace,
	Escape,
	Interrupt, // ^C
	Char, // a printable byte, in App_Event.ch
}

App_Event :: struct {
	key: App_Key,
	ch:  byte,
}

App :: struct {
	kind: App_Kind,
	tick: time.Duration, // 0: redraw on input only
	next: time.Time,

	// Partial escape sequence carried across input chunks.
	esc:     [8]byte,
	esc_len: int,

	snake: Snake,
	mines: Mines,
	typer: Typer,
}

// How many held-back notices are kept while an app is open. Past this they
// are counted but not stored: a busy server must not grow a buffer for a
// session that is playing a game.
MAX_MISSED_NOTICES :: 20
MAX_MISSED_NOTICE_BYTES :: 4096

app_active :: proc(c: ^Client) -> bool {
	return c.app.kind != .None
}

// Whether a command may open a full-screen app from where it is running.
// Inside a pipeline, a script or a background job there is no screen of its
// own to take over.
app_can_start :: proc(ctx: ^Cmd_Ctx, name: string) -> bool {
	if ctx.capture != nil {
		errf(ctx, "%s: needs the terminal, not a pipe\n", name)
		return false
	}
	if ctx.detached || ctx.script_stop != nil || ctx.in_list {
		errf(ctx, "%s: can only be started from the prompt\n", name)
		return false
	}
	if app_active(ctx.client) || editor_active(ctx.client) {
		errf(ctx, "%s: something else is already full-screen\n", name)
		return false
	}
	return true
}

// Takes over the screen: alternate buffer, hidden cursor, notices held.
app_start :: proc(c: ^Client, kind: App_Kind, tick: time.Duration) {
	c.app.kind = kind
	c.app.tick = tick
	c.app.next = time.time_add(time.now(), tick)
	c.app.esc_len = 0

	client_set_fullscreen(c, true, app_name(kind))
	client_send(c, "\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H")
	// Tells a touch client to offer a game pad instead of the key bar.
	client_send_control(c, control_msg_str("app", "name", app_name(kind)))
}

// Changes the tick rate of the running app; 0 stops ticking.
app_set_tick :: proc(c: ^Client, tick: time.Duration) {
	c.app.tick = tick
	c.app.next = time.time_add(time.now(), tick)
}

// Hands the screen back to the shell and shows whatever was said meanwhile.
app_stop :: proc(c: ^Client) {
	app_free_state(&c.app)
	c.app = App{}

	client_send(c, "\x1b[?25h\x1b[?1049l")
	client_send_control(c, control_msg_str("app", "name", ""))
	client_end_fullscreen(c)
}

// Releases an app's memory without touching the socket, for teardown.
app_destroy :: proc(a: ^App) {
	app_free_state(a)
	a^ = App{}
}

@(private = "file")
app_free_state :: proc(a: ^App) {
	snake_free(&a.snake)
	mines_free(&a.mines)
	typer_free(&a.typer)
}

app_name :: proc(kind: App_Kind) -> string {
	switch kind {
	case .None:
		return ""
	case .Snake:
		return "snake"
	case .Mines:
		return "mines"
	case .Typer:
		return "typer"
	case .Top:
		return "top"
	}
	return ""
}

// How long the executor may sleep before the app needs a tick. ok is false
// when no app is ticking, and the executor may wait for input indefinitely.
app_wait :: proc(c: ^Client) -> (wait: time.Duration, ok: bool) {
	if c.app.kind == .None || c.app.tick <= 0 {
		return 0, false
	}
	return time.diff(time.now(), c.app.next), true
}

// Runs the app's tick if one is due.
app_tick_if_due :: proc(c: ^Client) {
	if c.app.kind == .None || c.app.tick <= 0 {
		return
	}
	now := time.now()
	if time.diff(now, c.app.next) > 0 {
		return
	}
	// Scheduled from the previous deadline so the pace does not drift, but
	// never left in the past: after a long stall, one tick, not a burst.
	c.app.next = time.time_add(c.app.next, c.app.tick)
	if time.diff(now, c.app.next) <= 0 {
		c.app.next = time.time_add(now, c.app.tick)
	}

	switch c.app.kind {
	case .None:
	case .Snake:
		snake_tick(c)
	case .Mines:
		mines_tick(c)
	case .Typer:
		typer_tick(c)
	case .Top:
		top_tick(c)
	}
}

// Decodes raw input into key events and hands each to the running app.
app_input :: proc(c: ^Client, data: string) {
	for i in 0 ..< len(data) {
		if !app_active(c) {
			return // the previous key closed it; the rest is not ours
		}
		ch := data[i]

		if c.app.esc_len > 0 {
			if c.app.esc_len >= len(c.app.esc) {
				c.app.esc_len = 0
				continue
			}
			c.app.esc[c.app.esc_len] = ch
			c.app.esc_len += 1
			seq := string(c.app.esc[:c.app.esc_len])

			// ESC [ X and ESC O X are the cursor keys, in normal and
			// application mode respectively.
			if c.app.esc_len == 2 && ch != '[' && ch != 'O' {
				c.app.esc_len = 0
				app_dispatch(c, {key = .Escape})
				continue
			}
			if c.app.esc_len < 3 || ch < 0x40 || ch > 0x7e {
				continue
			}
			length := c.app.esc_len
			c.app.esc_len = 0
			if length != 3 {
				continue
			}
			switch seq[2] {
			case 'A':
				app_dispatch(c, {key = .Up})
			case 'B':
				app_dispatch(c, {key = .Down})
			case 'C':
				app_dispatch(c, {key = .Right})
			case 'D':
				app_dispatch(c, {key = .Left})
			}
			continue
		}

		switch ch {
		case KEY_ESC:
			// A lone ESC at the end of a chunk is the Escape key; one followed
			// by more bytes starts a sequence.
			if i == len(data) - 1 {
				app_dispatch(c, {key = .Escape})
			} else {
				c.app.esc[0] = ch
				c.app.esc_len = 1
			}
		case KEY_CTRL_C:
			app_dispatch(c, {key = .Interrupt})
		case KEY_ENTER, '\n':
			app_dispatch(c, {key = .Enter})
		case ' ':
			app_dispatch(c, {key = .Space, ch = ' '})
		case KEY_BACKSPACE, KEY_BACKSPACE_ALT:
			app_dispatch(c, {key = .Backspace})
		case:
			if ch >= 0x20 && ch < 0x7f {
				app_dispatch(c, {key = .Char, ch = ch})
			}
		}
	}
}

@(private = "file")
app_dispatch :: proc(c: ^Client, ev: App_Event) {
	switch c.app.kind {
	case .None:
	case .Snake:
		snake_key(c, ev)
	case .Mines:
		mines_key(c, ev)
	case .Typer:
		typer_key(c, ev)
	case .Top:
		top_key(c, ev)
	}
}

// WASD and vi keys, for games that steer.
app_steer :: proc(ev: App_Event) -> App_Key {
	if ev.key != .Char {
		return ev.key
	}
	switch ev.ch {
	case 'w', 'W', 'k', 'K':
		return .Up
	case 's', 'S', 'j', 'J':
		return .Down
	case 'a', 'A', 'h', 'H':
		return .Left
	case 'd', 'D', 'l', 'L':
		return .Right
	}
	return .Char
}

// ---------------------------------------------------------------------------
// Held-back notices
// ---------------------------------------------------------------------------

// `label` says what took the screen, for `top`; it must be a string literal.
client_set_fullscreen :: proc(c: ^Client, on: bool, label := "") {
	sync.mutex_lock(&c.state_lock)
	defer sync.mutex_unlock(&c.state_lock)
	c.fullscreen = on
	c.screen_label = on ? label : ""
}

// Leaves full-screen mode and prints what arrived while it was on, followed
// by the prompt.
client_end_fullscreen :: proc(c: ^Client) {
	sync.mutex_lock(&c.state_lock)
	defer sync.mutex_unlock(&c.state_lock)
	c.fullscreen = false
	c.screen_label = ""
	missed := c.missed
	dropped := c.missed_dropped
	c.missed = nil
	c.missed_dropped = 0

	b := strings.builder_make(context.temp_allocator)
	for m in missed {
		strings.write_string(&b, m)
		delete(m)
	}
	delete(missed)
	if dropped > 0 {
		strings.write_string(&b, "\x1b[90m(and ")
		strings.write_int(&b, dropped)
		strings.write_string(&b, " more while you were away)\x1b[0m\r\n")
	}
	strings.write_string(&b, client_redraw_string_locked(c, context.temp_allocator))
	client_send(c, strings.to_string(b))
}

// Whether a held-back notice is waiting, for an app's status line.
client_has_missed :: proc(c: ^Client) -> int {
	sync.mutex_lock(&c.state_lock)
	defer sync.mutex_unlock(&c.state_lock)
	return len(c.missed) + c.missed_dropped
}
