package main

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:time"

// ---------------------------------------------------------------------------
// snake
//
// Steer with the arrows, WASD or hjkl; eat to grow; walls and your own tail
// end the run. The pace quickens as the score climbs. Scores go to
// /var/games/snake.scores.
//
// The board is sized once, from the terminal, when the game starts: resizing
// mid-game redraws what fits but never changes the rules under the player.
// ---------------------------------------------------------------------------

SNAKE_MIN_W :: 12
SNAKE_MAX_W :: 32
SNAKE_MIN_H :: 8
SNAKE_MAX_H :: 20

SNAKE_START_TICK :: 150 * time.Millisecond
SNAKE_FAST_TICK  :: 70 * time.Millisecond

Cell :: [2]int

Snake :: struct {
	w, h:     int,
	body:     [dynamic]Cell, // head first
	dir:      Cell,
	// Turns typed between two ticks, applied one per tick, so a quick
	// "up, left" is not collapsed into whichever came last.
	turns:    [4]Cell,
	turn_n:   int,
	food:     Cell,
	grow:     int,
	score:    int,
	alive:    bool,
	paused:   bool,
	best:     int,
	rank:     int,
	finished: bool,
	won:      bool,
}

cmd_snake :: proc(ctx: ^Cmd_Ctx, args: []string) {
	if !app_can_start(ctx, "snake") {
		return
	}
	c := ctx.client
	cols, rows := client_cols(c), client_rows(c)
	if cols < SNAKE_MIN_W * 2 + 2 || rows < SNAKE_MIN_H + 4 {
		errf(ctx, "snake: the terminal is too small (need %dx%d)\n", SNAKE_MIN_W * 2 + 2, SNAKE_MIN_H + 4)
		return
	}

	app_start(c, .Snake, SNAKE_START_TICK)
	snake_reset(c)
	snake_draw(c)
}

snake_free :: proc(s: ^Snake) {
	delete(s.body)
	s^ = Snake{}
}

@(private = "file")
snake_reset :: proc(c: ^Client) {
	s := &c.app.snake
	delete(s.body)

	cols, rows := client_cols(c), client_rows(c)
	s^ = Snake {
		w     = clamp_int((cols - 2) / 2, SNAKE_MIN_W, SNAKE_MAX_W),
		h     = clamp_int(rows - 4, SNAKE_MIN_H, SNAKE_MAX_H),
		dir   = {1, 0},
		alive = true,
	}
	s.body = make([dynamic]Cell, 0, 64)
	mid := Cell{s.w / 3, s.h / 2}
	for i in 0 ..< 4 {
		append(&s.body, Cell{mid.x - i, mid.y})
	}
	s.best = scores_best_for("snake", client_get_name(c, context.temp_allocator), false)
	snake_place_food(s)
	app_set_tick(c, SNAKE_START_TICK)
}

@(private = "file")
snake_place_food :: proc(s: ^Snake) {
	free_cells := s.w * s.h - len(s.body)
	if free_cells <= 0 {
		return
	}
	// Pick the nth free cell rather than retrying random ones: bounded time
	// even when the board is almost full.
	n := rand.int_max(free_cells)
	for y in 0 ..< s.h {
		for x in 0 ..< s.w {
			if snake_occupies(s, {x, y}) {
				continue
			}
			if n == 0 {
				s.food = {x, y}
				return
			}
			n -= 1
		}
	}
}

@(private = "file")
snake_occupies :: proc(s: ^Snake, cell: Cell) -> bool {
	for part in s.body {
		if part == cell {
			return true
		}
	}
	return false
}

snake_key :: proc(c: ^Client, ev: App_Event) {
	s := &c.app.snake

	switch ev.key {
	case .Interrupt, .Escape:
		app_stop(c)
		return
	case .Char:
		switch ev.ch {
		case 'q', 'Q':
			app_stop(c)
			return
		case 'p', 'P':
			if s.alive {
				snake_toggle_pause(c)
				snake_draw(c)
			}
			return
		case 'r', 'R':
			if !s.alive {
				snake_reset(c)
				snake_draw(c)
			}
			return
		}
	case .Space, .Enter:
		if !s.alive {
			snake_reset(c)
			snake_draw(c)
		} else {
			snake_toggle_pause(c)
			snake_draw(c)
		}
		return
	case .None, .Up, .Down, .Left, .Right, .Backspace:
	}

	turn: Cell
	switch app_steer(ev) {
	case .Up:
		turn = {0, -1}
	case .Down:
		turn = {0, 1}
	case .Left:
		turn = {-1, 0}
	case .Right:
		turn = {1, 0}
	case .None, .Enter, .Space, .Backspace, .Escape, .Interrupt, .Char:
		return
	}
	if !s.alive || s.paused || s.turn_n >= len(s.turns) {
		return
	}
	// Compare against the last queued direction, so a reversal is refused
	// against where the snake will be heading, not where it was.
	last := s.turn_n > 0 ? s.turns[s.turn_n - 1] : s.dir
	if turn == last || turn == -last {
		return
	}
	s.turns[s.turn_n] = turn
	s.turn_n += 1
}

snake_tick :: proc(c: ^Client) {
	s := &c.app.snake
	if !s.alive || s.paused {
		return
	}

	if s.turn_n > 0 {
		s.dir = s.turns[0]
		for i in 1 ..< s.turn_n {
			s.turns[i - 1] = s.turns[i]
		}
		s.turn_n -= 1
	}

	head := s.body[0] + s.dir
	hits_wall := head.x < 0 || head.y < 0 || head.x >= s.w || head.y >= s.h

	// Moving into the cell the tail is about to leave is allowed.
	tail_moves := s.grow == 0
	hits_self := false
	for part, i in s.body {
		if i == len(s.body) - 1 && tail_moves {
			break
		}
		if part == head {
			hits_self = true
			break
		}
	}

	if hits_wall || hits_self {
		snake_game_over(c)
		return
	}

	inject_at(&s.body, 0, head)
	if s.grow > 0 {
		s.grow -= 1
	} else {
		pop(&s.body)
	}

	if head == s.food {
		s.score += 10
		s.grow += 2
		if len(s.body) < s.w * s.h {
			snake_place_food(s)
			app_set_tick(c, snake_tick_interval(s))
		}
	}
	if len(s.body) == s.w * s.h {
		s.won = true
		snake_game_over(c)
		return
	}

	snake_draw(c)
}

@(private = "file")
snake_tick_interval :: proc(s: ^Snake) -> time.Duration {
	speedup := time.Duration(s.score / 10) * 4 * time.Millisecond
	return max(SNAKE_FAST_TICK, SNAKE_START_TICK - speedup)
}

@(private = "file")
snake_toggle_pause :: proc(c: ^Client) {
	s := &c.app.snake
	s.paused = !s.paused
	app_set_tick(c, s.paused ? 0 : snake_tick_interval(s))
}

@(private = "file")
snake_game_over :: proc(c: ^Client) {
	s := &c.app.snake
	s.alive = false
	app_set_tick(c, 0)
	if s.score > 0 && !s.finished {
		s.rank = scores_record("snake", client_get_name(c, context.temp_allocator), s.score, false)
		achieve(c, .Snake_Player)
		if s.score >= 200 {
			achieve(c, .Snake_Master)
		}
	}
	s.finished = true
	snake_draw(c)
}

@(private = "file")
snake_draw :: proc(c: ^Client) {
	s := &c.app.snake
	b := strings.builder_make(context.temp_allocator)

	strings.write_string(&b, "\x1b[H")

	best := max(s.best, s.score)
	fmt.sbprintf(&b, "\x1b[1;32m SNAKE\x1b[0m  score \x1b[1m%d\x1b[0m   best %d", s.score, best)
	if n := client_has_missed(c); n > 0 {
		fmt.sbprintf(&b, "   \x1b[33m✉ %d\x1b[0m", n)
	}
	strings.write_string(&b, "\x1b[K\r\n")

	strings.write_string(&b, "\x1b[90m┌")
	for _ in 0 ..< s.w * 2 {
		strings.write_string(&b, "─")
	}
	strings.write_string(&b, "┐\x1b[0m\x1b[K\r\n")

	// One pass over the body per row would be O(w*h*len); a grid is cheaper
	// and simpler.
	grid := make([]u8, s.w * s.h, context.temp_allocator)
	for part, i in s.body {
		if part.x >= 0 && part.y >= 0 && part.x < s.w && part.y < s.h {
			grid[part.y * s.w + part.x] = i == 0 ? 2 : 1
		}
	}
	if !s.won && s.food.x < s.w && s.food.y < s.h {
		grid[s.food.y * s.w + s.food.x] = 3
	}

	for y in 0 ..< s.h {
		strings.write_string(&b, "\x1b[90m│\x1b[0m")
		current: u8 = 255
		for x in 0 ..< s.w {
			v := grid[y * s.w + x]
			if v != current {
				switch v {
				case 0:
					strings.write_string(&b, "\x1b[0m")
				case 1:
					strings.write_string(&b, "\x1b[32m")
				case 2:
					strings.write_string(&b, s.alive ? "\x1b[92m" : "\x1b[91m")
				case 3:
					strings.write_string(&b, "\x1b[91m")
				}
				current = v
			}
			strings.write_string(&b, v == 0 ? "  " : (v == 3 ? "●●" : "██"))
		}
		strings.write_string(&b, "\x1b[0m\x1b[90m│\x1b[0m\x1b[K\r\n")
	}

	strings.write_string(&b, "\x1b[90m└")
	for _ in 0 ..< s.w * 2 {
		strings.write_string(&b, "─")
	}
	strings.write_string(&b, "┘\x1b[0m\x1b[K\r\n")

	switch {
	case s.won:
		fmt.sbprintf(&b, " \x1b[1;92mboard cleared!\x1b[0m · r: again · q: quit")
	case !s.alive:
		if s.rank > 0 {
			fmt.sbprintf(&b, " \x1b[1;91mgame over\x1b[0m — \x1b[93m#%d on the leaderboard!\x1b[0m  r: again  q: quit", s.rank)
		} else {
			strings.write_string(&b, " \x1b[1;91mgame over\x1b[0m — r: play again  q: quit  (try `scores`)")
		}
	case s.paused:
		strings.write_string(&b, " \x1b[33mpaused\x1b[0m — p or space to resume, q to quit")
	case:
		strings.write_string(&b, " \x1b[90marrows / wasd / hjkl · p pause · q quit\x1b[0m")
	}
	strings.write_string(&b, "\x1b[K\x1b[J")

	client_send(c, strings.to_string(b))
}
