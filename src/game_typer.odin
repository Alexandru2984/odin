package main

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:time"

// ---------------------------------------------------------------------------
// typer
//
// A typing test. Type the passage shown; correct characters turn green,
// mistakes red. The clock starts on the first keystroke. Words per minute
// counts correct characters (five to a word) and goes to the leaderboard when
// accuracy is at least 90% — speed bought with errors does not count.
// ---------------------------------------------------------------------------

TYPER_MIN_ACCURACY :: 90
// Past this nobody is typing: it is a paste or a script, and it does not reach
// the leaderboard.
TYPER_MAX_WPM :: 250

// Plain ASCII on purpose: every character on the page must be one the player
// can type on any keyboard layout without a compose key.
@(rodata)
TYPER_PASSAGES := [?]string {
	"The quick brown fox jumps over the lazy dog while the cat watches from the warm windowsill.",
	"A shell is a small language for gluing programs together, and pipes are its most useful idea.",
	"Every file here lives in memory and is shared with everyone who is online at the same time.",
	"Practice does not make perfect; it makes permanent, so slow down and type every word right.",
	"Good tools stay out of the way until you need them, and then they are exactly where you left them.",
	"The best time to plant a tree was twenty years ago. The second best time is right now.",
	"Simple things should be simple, and complex things should be possible without a fight.",
	"Read the error message twice before you search for it; the answer is often in the first line.",
	"Small steps taken every day carry you further than giant leaps you only plan to take.",
	"Write code for the person who will read it next, because that person is usually you.",
	"Measure twice and cut once, then check the cut, because the ruler might have been wrong.",
	"A terminal is a window into a machine that will do exactly what you say, not what you mean.",
	"Bright stars and a quiet sea guided the small boat home long before anyone had a map.",
	"Curiosity is the engine of learning; the questions you ask decide the things you discover.",
	"Keep your hands relaxed, your eyes on the text, and let your fingers find the keys.",
	"Rain on the roof, tea on the desk, and a long list of commands waiting to be tried.",
}

Typer :: struct {
	text:     string, // borrowed from TYPER_PASSAGES
	typed:    [dynamic]byte,
	started:  bool,
	start:    time.Time,
	strokes:  int, // every printable key pressed
	mistakes: int, // keys that did not match when pressed
	done:     bool,
	seconds:  f64,
	wpm:      int,
	accuracy: int,
	rank:     int,
}

cmd_typer :: proc(ctx: ^Cmd_Ctx, args: []string) {
	if !app_can_start(ctx, "typer") {
		return
	}
	c := ctx.client
	if client_cols(c) < 30 || client_rows(c) < 10 {
		errf(ctx, "typer: the terminal is too small\n")
		return
	}
	app_start(c, .Typer, 0)
	typer_reset(c)
	typer_draw(c)
}

typer_free :: proc(t: ^Typer) {
	delete(t.typed)
	t^ = Typer{}
}

@(private = "file")
typer_reset :: proc(c: ^Client) {
	t := &c.app.typer
	delete(t.typed)
	t^ = Typer{}
	t.text = rand.choice(TYPER_PASSAGES[:])
	t.typed = make([dynamic]byte, 0, len(t.text))
	app_set_tick(c, 0)
}

typer_key :: proc(c: ^Client, ev: App_Event) {
	t := &c.app.typer

	switch ev.key {
	case .Interrupt, .Escape:
		app_stop(c)
		return
	case .Enter:
		if t.done {
			typer_reset(c)
			typer_draw(c)
		}
		return
	case .Backspace:
		if !t.done && len(t.typed) > 0 {
			pop(&t.typed)
			typer_draw(c)
		}
		return
	case .Char, .Space:
		if t.done {
			if ev.ch == 'q' || ev.ch == 'Q' {
				app_stop(c)
			} else if ev.ch == 'r' || ev.ch == 'R' || ev.key == .Space {
				typer_reset(c)
				typer_draw(c)
			}
			return
		}
		if len(t.typed) >= len(t.text) {
			return
		}
		if !t.started {
			t.started = true
			t.start = time.now()
			app_set_tick(c, 500 * time.Millisecond) // live wpm on the status line
		}
		t.strokes += 1
		if ev.ch != t.text[len(t.typed)] {
			t.mistakes += 1
		}
		append(&t.typed, ev.ch)
		if len(t.typed) == len(t.text) {
			typer_finish(c)
		}
		typer_draw(c)
	case .None, .Up, .Down, .Left, .Right:
	}
}

typer_tick :: proc(c: ^Client) {
	if !c.app.typer.done {
		typer_draw(c)
	}
}

@(private = "file")
typer_correct :: proc(t: ^Typer) -> int {
	n := 0
	for i in 0 ..< len(t.typed) {
		if t.typed[i] == t.text[i] {
			n += 1
		}
	}
	return n
}

// Words per minute, counting five correct characters as a word.
typer_wpm :: proc(correct: int, seconds: f64) -> int {
	if seconds <= 0 || correct <= 0 {
		return 0
	}
	return int(min(f64(correct) / 5.0 / (seconds / 60.0) + 0.5, 1e6))
}

@(private = "file")
typer_finish :: proc(c: ^Client) {
	t := &c.app.typer
	t.done = true
	t.seconds = time.duration_seconds(time.since(t.start))
	t.wpm = typer_wpm(typer_correct(t), t.seconds)
	t.accuracy = t.strokes > 0 ? (t.strokes - t.mistakes) * 100 / t.strokes : 0
	app_set_tick(c, 0)

	if t.accuracy >= TYPER_MIN_ACCURACY && t.wpm > 0 && t.wpm <= TYPER_MAX_WPM {
		t.rank = scores_record("typer", client_get_name(c, context.temp_allocator), t.wpm, false)
		if t.wpm >= 60 {
			achieve(c, .Speed_Typist)
		}
	}
}

@(private = "file")
typer_draw :: proc(c: ^Client) {
	t := &c.app.typer
	cols := client_cols(c)
	width := clamp_int(cols - 4, 20, 76)

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "\x1b[H")

	seconds := t.seconds
	if !t.done && t.started {
		seconds = time.duration_seconds(time.since(t.start))
	}
	// The live figure only means something after a second or two.
	wpm := t.done ? t.wpm : (seconds >= 2 ? typer_wpm(typer_correct(t), seconds) : 0)
	fmt.sbprintf(&b, "\x1b[1;35m TYPER\x1b[0m  wpm \x1b[1m%d\x1b[0m  time %ds  progress %d%%",
		wpm, int(seconds), len(t.typed) * 100 / max(len(t.text), 1))
	if n := client_has_missed(c); n > 0 {
		fmt.sbprintf(&b, "   \x1b[33m✉ %d\x1b[0m", n)
	}
	strings.write_string(&b, "\x1b[K\r\n\x1b[K\r\n  ")

	// Word-wrap the passage, colouring each character by what was typed.
	col := 0
	i := 0
	for i < len(t.text) {
		// Length of the word starting here, to wrap before it, not inside it.
		j := i
		for j < len(t.text) && t.text[j] != ' ' {
			j += 1
		}
		if col > 0 && col + (j - i) > width {
			strings.write_string(&b, "\x1b[0m\x1b[K\r\n  ")
			col = 0
		}
		for k in i ..< min(j + 1, len(t.text)) {
			ch := t.text[k]
			switch {
			case k < len(t.typed) && t.typed[k] == ch:
				strings.write_string(&b, "\x1b[0;32m")
			case k < len(t.typed):
				strings.write_string(&b, "\x1b[0;41;97m") // a miss shows what was expected
			case k == len(t.typed) && !t.done:
				strings.write_string(&b, "\x1b[0;4;1m") // the next character to type
			case:
				strings.write_string(&b, "\x1b[0;90m")
			}
			strings.write_byte(&b, ch)
			col += 1
		}
		i = j + 1
	}
	strings.write_string(&b, "\x1b[0m\x1b[K\r\n\x1b[K\r\n")

	switch {
	case t.done:
		fmt.sbprintf(&b, "  \x1b[1;92m%d wpm\x1b[0m at \x1b[1m%d%%\x1b[0m accuracy in %.1fs", t.wpm, t.accuracy, t.seconds)
		strings.write_string(&b, "\x1b[K\r\n  ")
		switch {
		case t.rank > 0:
			fmt.sbprintf(&b, "\x1b[93m#%d on the leaderboard!\x1b[0m", t.rank)
		case t.wpm > TYPER_MAX_WPM:
			strings.write_string(&b, "\x1b[90mfaster than any human types — not recorded\x1b[0m")
		case t.accuracy < TYPER_MIN_ACCURACY:
			fmt.sbprintf(&b, "\x1b[90mscores need %d%% accuracy to count\x1b[0m", TYPER_MIN_ACCURACY)
		}
		strings.write_string(&b, "\x1b[K\r\n\x1b[K\r\n  \x1b[90mspace/enter: another passage · q: quit\x1b[0m")
	case !t.started:
		strings.write_string(&b, "  \x1b[90mstart typing — the clock starts with your first key · esc quits\x1b[0m")
	case:
		strings.write_string(&b, "  \x1b[90mbackspace fixes mistakes · esc quits\x1b[0m")
	}
	strings.write_string(&b, "\x1b[K\x1b[J")
	client_send(c, strings.to_string(b))
}
