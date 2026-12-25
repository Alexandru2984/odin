package main

import "base:intrinsics"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// ---------------------------------------------------------------------------
// top
//
// A live view of the machine: uptime, storage, activity counters, who is
// connected and what is running, redrawn every second. It shows nothing that
// `who`, `ps -a` and `free` do not already show anyone — the commands in the
// process list are the same redacted display strings `ps -a` prints.
// ---------------------------------------------------------------------------

TOP_TICK :: time.Second

cmd_top :: proc(ctx: ^Cmd_Ctx, args: []string) {
	if !app_can_start(ctx, "top") {
		return
	}
	c := ctx.client
	if client_cols(c) < 30 || client_rows(c) < 12 {
		errf(ctx, "top: the terminal is too small\n")
		return
	}
	app_start(c, .Top, TOP_TICK)
	top_draw(c)
}

top_key :: proc(c: ^Client, ev: App_Event) {
	switch ev.key {
	case .Interrupt, .Escape:
		app_stop(c)
	case .Char:
		if ev.ch == 'q' || ev.ch == 'Q' {
			app_stop(c)
		} else {
			top_draw(c)
		}
	case .Space, .Enter:
		top_draw(c)
	case .None, .Up, .Down, .Left, .Right, .Backspace:
	}
}

top_tick :: proc(c: ^Client) {
	top_draw(c)
}

@(private = "file")
Top_Session :: struct {
	name:   string,
	authed: bool,
	idle:   int,
	screen: string,
	is_me:  bool,
}

@(private = "file")
top_sessions :: proc(me: int) -> []Top_Session {
	rows := make([dynamic]Top_Session, context.temp_allocator)
	now := time.now()
	sync.mutex_lock(&g_clients_lock)
	for other in g_clients {
		sync.mutex_lock(&other.state_lock)
		append(
			&rows,
			Top_Session {
				name = strings.clone(other.name, context.temp_allocator),
				authed = len(other.user) > 0,
				idle = int(time.duration_seconds(time.diff(other.last_activity, now))),
				screen = other.screen_label, // a literal, safe to keep
				is_me = other.id == me,
			},
		)
		sync.mutex_unlock(&other.state_lock)
	}
	sync.mutex_unlock(&g_clients_lock)

	// Most recently active first.
	slice.sort_by(rows[:], proc(a, b: Top_Session) -> bool {
		return a.idle < b.idle || (a.idle == b.idle && a.name < b.name)
	})
	return rows[:]
}

@(private = "file")
top_bar :: proc(b: ^strings.Builder, used: int, limit: int, width: int) {
	frac := limit > 0 ? f64(used) / f64(limit) : 0
	filled := clamp_int(int(frac * f64(width) + 0.5), 0, width)
	colour := frac < 0.6 ? "32" : (frac < 0.85 ? "33" : "31")
	fmt.sbprintf(b, "\x1b[%sm", colour)
	for i in 0 ..< width {
		strings.write_string(b, i < filled ? "█" : "░")
	}
	fmt.sbprintf(b, "\x1b[0m %3d%%", int(frac * 100 + 0.5))
}

@(private = "file")
top_draw :: proc(c: ^Client) {
	cols := client_cols(c)
	rows := client_rows(c)
	narrow := cols < 60

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "\x1b[H")

	now := time.now()
	h, mi, s := time.clock_from_time(now)
	up := int(time.duration_seconds(time.since(g_started_at)))
	running, _ := proc_counts()
	sessions := top_sessions(c.id)
	if narrow {
		fmt.sbprintf(&b, "\x1b[1;36m top\x1b[0m up %s · \x1b[1m%d\x1b[0m online · %d run",
			duration_short(up, context.temp_allocator), len(sessions), running)
	} else {
		fmt.sbprintf(&b, "\x1b[1;36m top\x1b[0m %02d:%02d:%02d UTC · up %s · \x1b[1m%d\x1b[0m online · %d running",
			h, mi, s, duration_short(up, context.temp_allocator), len(sessions), running)
	}
	if n := client_has_missed(c); n > 0 {
		fmt.sbprintf(&b, "  \x1b[33m✉ %d\x1b[0m", n)
	}
	strings.write_string(&b, "\x1b[K\r\n")

	u := vfs_usage(&g_vfs)
	bar_w := narrow ? 10 : 20
	strings.write_string(&b, " storage ")
	top_bar(&b, u.total_bytes, u.max_bytes, bar_w)
	if narrow {
		fmt.sbprintf(&b, "  %s", human_size(u.total_bytes, context.temp_allocator))
	} else {
		fmt.sbprintf(&b, "  %s / %s", human_size(u.total_bytes, context.temp_allocator), human_size(u.max_bytes, context.temp_allocator))
	}
	strings.write_string(&b, "\x1b[K\r\n entries ")
	top_bar(&b, u.entries, u.max_entries, bar_w)
	if narrow {
		fmt.sbprintf(&b, "  %d\x1b[K\r\n", u.entries)
	} else {
		fmt.sbprintf(&b, "  %d / %d\x1b[K\r\n", u.entries, u.max_entries)
	}

	commands := intrinsics.atomic_load(&g_metrics.commands_total)
	jobs := intrinsics.atomic_load(&g_metrics.jobs_started)
	sent := human_size(intrinsics.atomic_load(&g_metrics.bytes_sent), context.temp_allocator)
	if narrow {
		fmt.sbprintf(&b, " \x1b[90mcmds\x1b[0m %d \x1b[90mjobs\x1b[0m %d \x1b[90mout\x1b[0m %s\x1b[K\r\n", commands, jobs, sent)
	} else {
		fmt.sbprintf(
			&b,
			" \x1b[90mcommands\x1b[0m %d \x1b[90mjobs\x1b[0m %d \x1b[90mscripts\x1b[0m %d \x1b[90min\x1b[0m %s \x1b[90mout\x1b[0m %s\x1b[K\r\n",
			commands,
			jobs,
			intrinsics.atomic_load(&g_metrics.scripts_run),
			human_size(intrinsics.atomic_load(&g_metrics.bytes_received), context.temp_allocator),
			sent,
		)
	}
	strings.write_string(&b, "\x1b[K\r\n")
	used := 5

	// The rest of the screen is split between sessions and processes, with
	// the footer line kept free.
	avail := max(rows - used - 1, 4)
	procs := proc_snapshot(0, false, context.temp_allocator)
	slice.sort_by(procs, proc(a, b: Process) -> bool {
		ar, br := a.state == .Running, b.state == .Running
		if ar != br {
			return ar
		}
		return a.pid > b.pid
	})
	session_rows := min(len(sessions), max(avail / 2 - 1, 1))
	proc_rows := max(avail - session_rows - 3, 1)

	name_w := narrow ? 12 : 20
	if narrow {
		fmt.sbprintf(&b, "\x1b[7m %-*s %5s  %-8s\x1b[K\x1b[0m\r\n", name_w, "SESSION", "IDLE", "SCREEN")
	} else {
		fmt.sbprintf(&b, "\x1b[7m %-*s %-8s %5s  %-10s\x1b[K\x1b[0m\r\n", name_w, "SESSION", "TYPE", "IDLE", "SCREEN")
	}
	for r, i in sessions {
		if i >= session_rows {
			break
		}
		marker := r.is_me ? " \x1b[32m<- you\x1b[0m" : ""
		screen := len(r.screen) > 0 ? r.screen : "shell"
		name := truncate_runes(sanitize_text(r.name, MAX_NAME_LEN, context.temp_allocator), name_w, context.temp_allocator)
		idle := duration_short(r.idle, context.temp_allocator)
		if narrow {
			fmt.sbprintf(&b, " %-*s %5s  %-8s%s\x1b[K\r\n", name_w, name, idle, screen, marker)
		} else {
			fmt.sbprintf(&b, " %-*s %-8s %5s  %-10s%s\x1b[K\r\n", name_w, name, r.authed ? "account" : "guest", idle, screen, marker)
		}
	}
	if len(sessions) > session_rows {
		fmt.sbprintf(&b, " \x1b[90m… and %d more\x1b[0m\x1b[K\r\n", len(sessions) - session_rows)
	} else {
		strings.write_string(&b, "\x1b[K\r\n")
	}

	cmd_w := max(cols - (narrow ? 22 : 41), 10)
	if narrow {
		fmt.sbprintf(&b, "\x1b[7m %6s %-8s %-*s\x1b[K\x1b[0m\r\n", "PID", "STATE", cmd_w, "COMMAND")
	} else {
		fmt.sbprintf(&b, "\x1b[7m %6s %-14s %-8s %6s  %-*s\x1b[K\x1b[0m\r\n", "PID", "USER", "STATE", "TIME", cmd_w, "COMMAND")
	}
	unix := time.time_to_unix(now)
	for p, i in procs {
		if i >= proc_rows {
			break
		}
		state := process_state_string(p.state)
		colour := p.state == .Running ? "\x1b[32m" : "\x1b[90m"
		command := truncate_runes(p.command, cmd_w, context.temp_allocator)
		if narrow {
			fmt.sbprintf(&b, " %s %s%-8s\x1b[0m %s\x1b[K\r\n", pad_int_left(p.pid, 6), colour, state, command)
			continue
		}
		until := p.state == .Running ? unix : p.finished
		fmt.sbprintf(
			&b,
			" %s %-14s %s%-8s\x1b[0m %6s  %s\x1b[K\r\n",
			pad_int_left(p.pid, 6),
			truncate_runes(p.owner, 14, context.temp_allocator),
			colour,
			state,
			duration_short(int(max(until - p.started, 0)), context.temp_allocator),
			command,
		)
	}
	if len(procs) == 0 {
		strings.write_string(&b, " \x1b[90mnothing running\x1b[0m\x1b[K\r\n")
	}

	strings.write_string(&b, "\x1b[J")
	// The footer sits on the last row whatever the tables above took.
	fmt.sbprintf(&b, "\x1b[%d;1H\x1b[90m q quit · space refresh · updates every second\x1b[0m\x1b[K", rows)
	client_send(c, strings.to_string(b))
}
