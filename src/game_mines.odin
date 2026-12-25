package main

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:time"

// ---------------------------------------------------------------------------
// mines
//
// Clear the field without opening a mine. Arrows (or WASD/hjkl) move, space or
// enter opens, f flags. The first cell opened is always safe — mines are laid
// after it — so a game is never lost to the first click. Fastest clears go to
// /var/games/mines.scores (16x16) or mines9.scores (9x9, the size used when
// the terminal is too small for the full board, or with `mines -s`).
// ---------------------------------------------------------------------------

MINE_BIT :: u8(1)
OPEN_BIT :: u8(2)
FLAG_BIT :: u8(4)

Mines_State :: enum {
	Playing,
	Won,
	Lost,
}

Mines :: struct {
	w, h, count: int,
	cells:       []u8,
	cx, cy:      int,
	laid:        bool,
	started:     time.Time,
	elapsed:     int,
	opened:      int,
	flags:       int,
	state:       Mines_State,
	board_id:    string, // which leaderboard; a constant, never freed
	rank:        int,
}

cmd_mines :: proc(ctx: ^Cmd_Ctx, args: []string) {
	if !app_can_start(ctx, "mines") {
		return
	}
	c := ctx.client

	small := false
	for a in args {
		if a == "-s" || a == "--small" {
			small = true
		}
	}
	cols, rows := client_cols(c), client_rows(c)
	if cols < 9 * 2 + 4 || rows < 9 + 5 {
		errf(ctx, "mines: the terminal is too small\n")
		return
	}
	if cols < 16 * 2 + 4 || rows < 16 + 5 {
		small = true
	}

	app_start(c, .Mines, 0)
	mines_reset(c, small)
	mines_draw(c)
}

mines_free :: proc(m: ^Mines) {
	delete(m.cells)
	m^ = Mines{}
}

@(private = "file")
mines_reset :: proc(c: ^Client, small: bool) {
	m := &c.app.mines
	delete(m.cells)
	m^ = Mines{}
	if small {
		m.w, m.h, m.count, m.board_id = 9, 9, 10, "mines9"
	} else {
		m.w, m.h, m.count, m.board_id = 16, 16, 40, "mines"
	}
	m.cells = make([]u8, m.w * m.h)
	m.cx, m.cy = m.w / 2, m.h / 2
	app_set_tick(c, 0)
}

// Lays the mines anywhere except around the first opened cell, so that cell
// is not only safe but opens an area to start from.
@(private = "file")
mines_lay :: proc(m: ^Mines, safe_x, safe_y: int) {
	candidates := make([dynamic]int, 0, m.w * m.h, context.temp_allocator)
	for y in 0 ..< m.h {
		for x in 0 ..< m.w {
			if abs(x - safe_x) <= 1 && abs(y - safe_y) <= 1 {
				continue
			}
			append(&candidates, y * m.w + x)
		}
	}
	rand.shuffle(candidates[:])
	for i in 0 ..< min(m.count, len(candidates)) {
		m.cells[candidates[i]] |= MINE_BIT
	}
	m.laid = true
}

@(private = "file")
mines_around :: proc(m: ^Mines, x, y: int) -> int {
	n := 0
	for dy in -1 ..= 1 {
		for dx in -1 ..= 1 {
			nx, ny := x + dx, y + dy
			if (dx != 0 || dy != 0) && nx >= 0 && ny >= 0 && nx < m.w && ny < m.h {
				if m.cells[ny * m.w + nx] & MINE_BIT != 0 {
					n += 1
				}
			}
		}
	}
	return n
}

// Opens a cell, flooding outwards across empty ones. An explicit stack, not
// recursion, bounded by the board size.
@(private = "file")
mines_open :: proc(c: ^Client, x, y: int) {
	m := &c.app.mines
	i := y * m.w + x
	if m.cells[i] & (OPEN_BIT | FLAG_BIT) != 0 {
		return
	}
	if !m.laid {
		mines_lay(m, x, y)
		m.started = time.now()
		app_set_tick(c, time.Second) // the clock on the status line
	}

	if m.cells[i] & MINE_BIT != 0 {
		m.cells[i] |= OPEN_BIT
		mines_finish(c, .Lost)
		return
	}

	stack := make([dynamic]int, 0, 64, context.temp_allocator)
	append(&stack, i)
	for len(stack) > 0 {
		j := pop(&stack)
		if m.cells[j] & (OPEN_BIT | FLAG_BIT) != 0 {
			continue
		}
		m.cells[j] |= OPEN_BIT
		m.opened += 1
		cx, cy := j % m.w, j / m.w
		if mines_around(m, cx, cy) != 0 {
			continue
		}
		for dy in -1 ..= 1 {
			for dx in -1 ..= 1 {
				nx, ny := cx + dx, cy + dy
				if nx >= 0 && ny >= 0 && nx < m.w && ny < m.h {
					k := ny * m.w + nx
					if m.cells[k] & (OPEN_BIT | FLAG_BIT | MINE_BIT) == 0 {
						append(&stack, k)
					}
				}
			}
		}
	}

	if m.opened == m.w * m.h - m.count {
		mines_finish(c, .Won)
	}
}

@(private = "file")
mines_finish :: proc(c: ^Client, state: Mines_State) {
	m := &c.app.mines
	m.state = state
	m.elapsed = int(time.duration_seconds(time.since(m.started)))
	app_set_tick(c, 0)
	if state == .Won {
		m.rank = scores_record(m.board_id, client_get_name(c, context.temp_allocator), max(m.elapsed, 1), true)
		achieve(c, .Mine_Sweeper)
	} else {
		// Show where they all were.
		for i in 0 ..< len(m.cells) {
			if m.cells[i] & MINE_BIT != 0 {
				m.cells[i] |= OPEN_BIT
			}
		}
	}
}

mines_key :: proc(c: ^Client, ev: App_Event) {
	m := &c.app.mines

	switch ev.key {
	case .Interrupt, .Escape:
		app_stop(c)
		return
	case .Char:
		switch ev.ch {
		case 'q', 'Q':
			app_stop(c)
			return
		case 'r', 'R', 'n', 'N':
			mines_reset(c, m.board_id == "mines9")
			mines_draw(c)
			return
		case 'f', 'F', 'm', 'M':
			if m.state == .Playing {
				i := m.cy * m.w + m.cx
				if m.cells[i] & OPEN_BIT == 0 {
					m.cells[i] ~= FLAG_BIT
					m.flags += m.cells[i] & FLAG_BIT != 0 ? 1 : -1
				}
			}
			mines_draw(c)
			return
		}
	case .Space, .Enter:
		if m.state == .Playing {
			mines_open(c, m.cx, m.cy)
		} else {
			mines_reset(c, m.board_id == "mines9")
		}
		mines_draw(c)
		return
	case .None, .Up, .Down, .Left, .Right, .Backspace:
	}

	switch app_steer(ev) {
	case .Up:
		m.cy = (m.cy - 1 + m.h) % m.h
	case .Down:
		m.cy = (m.cy + 1) % m.h
	case .Left:
		m.cx = (m.cx - 1 + m.w) % m.w
	case .Right:
		m.cx = (m.cx + 1) % m.w
	case .None, .Enter, .Space, .Backspace, .Escape, .Interrupt, .Char:
		return
	}
	mines_draw(c)
}

mines_tick :: proc(c: ^Client) {
	mines_draw(c)
}

@(rodata)
MINE_COLOURS := [9]string{"", "94", "92", "91", "34", "31", "36", "37", "90"}

@(private = "file")
mines_draw :: proc(c: ^Client) {
	m := &c.app.mines
	b := strings.builder_make(context.temp_allocator)

	elapsed := m.elapsed
	if m.state == .Playing && m.laid {
		elapsed = int(time.duration_seconds(time.since(m.started)))
	}

	strings.write_string(&b, "\x1b[H")
	if client_cols(c) < 48 {
		fmt.sbprintf(&b, "\x1b[1;36m MINES\x1b[0m %dx%d m%d f%d %ds", m.w, m.h, m.count, m.flags, elapsed)
	} else {
		fmt.sbprintf(
			&b,
			"\x1b[1;36m MINES\x1b[0m  %dx%d  mines \x1b[1m%d\x1b[0m  flags %d  time \x1b[1m%ds\x1b[0m",
			m.w,
			m.h,
			m.count,
			m.flags,
			elapsed,
		)
	}
	if n := client_has_missed(c); n > 0 {
		fmt.sbprintf(&b, "   \x1b[33m✉ %d\x1b[0m", n)
	}
	strings.write_string(&b, "\x1b[K\r\n\x1b[90m┌")
	for _ in 0 ..< m.w * 2 + 1 {
		strings.write_string(&b, "─")
	}
	strings.write_string(&b, "┐\x1b[0m\x1b[K\r\n")

	for y in 0 ..< m.h {
		strings.write_string(&b, "\x1b[90m│\x1b[0m ")
		for x in 0 ..< m.w {
			v := m.cells[y * m.w + x]
			cursor := x == m.cx && y == m.cy && m.state == .Playing
			if cursor {
				strings.write_string(&b, "\x1b[7m")
			}
			switch {
			case v & OPEN_BIT == 0 && v & FLAG_BIT != 0:
				strings.write_string(&b, "\x1b[91m⚑")
			case v & OPEN_BIT == 0:
				strings.write_string(&b, "\x1b[90m·")
			case v & MINE_BIT != 0:
				strings.write_string(&b, "\x1b[1;91m*")
			case:
				n := mines_around(m, x, y)
				if n == 0 {
					strings.write_string(&b, " ")
				} else {
					fmt.sbprintf(&b, "\x1b[%sm%d", MINE_COLOURS[n], n)
				}
			}
			strings.write_string(&b, "\x1b[0m ")
		}
		strings.write_string(&b, "\x1b[90m│\x1b[0m\x1b[K\r\n")
	}

	strings.write_string(&b, "\x1b[90m└")
	for _ in 0 ..< m.w * 2 + 1 {
		strings.write_string(&b, "─")
	}
	strings.write_string(&b, "┘\x1b[0m\x1b[K\r\n")

	switch m.state {
	case .Playing:
		if client_cols(c) < 48 {
			strings.write_string(&b, " \x1b[90m↑↓←→ space f:flag q\x1b[0m")
		} else {
			strings.write_string(&b, " \x1b[90marrows move · space opens · f flags · q quit\x1b[0m")
		}
	case .Won:
		if m.rank > 0 {
			fmt.sbprintf(&b, " \x1b[1;92mcleared in %ds!\x1b[0m \x1b[93m#%d on the leaderboard\x1b[0m · space: again · q: quit", max(m.elapsed, 1), m.rank)
		} else {
			fmt.sbprintf(&b, " \x1b[1;92mcleared in %ds!\x1b[0m · space: again · q: quit", max(m.elapsed, 1))
		}
	case .Lost:
		strings.write_string(&b, " \x1b[1;91mboom.\x1b[0m · space: try again · q: quit")
	}
	strings.write_string(&b, "\x1b[K\x1b[J")
	client_send(c, strings.to_string(b))
}
