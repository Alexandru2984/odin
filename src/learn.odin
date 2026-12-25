package main

import "core:fmt"
import "core:strings"
import "core:sync"

// Interactive lessons run through the ordinary shell. A successful command
// matching the active exercise completes it; reading the lesson alone does
// not award progress. Guests retain their progress until they disconnect or
// sign in. Account progress is private and stored with the VFS snapshots.

LEARN_DIR :: "/var/learn"

Learn_Lesson :: enum u8 {
	Directory,
	Navigation,
	Listing,
	Reading,
	Quotes,
	Filtering,
	Pipeline,
	Redirect,
	Variable,
	Substitution,
	Condition,
	Background,
}

Learn_Progress :: bit_set[Learn_Lesson]

Learn_Exercise :: struct {
	id:          string,
	title:       string,
	instruction: string,
	command:     string,
}

@(rodata)
LEARN_EXERCISES := [Learn_Lesson]Learn_Exercise {
	.Directory    = {"directory", "Where am I?", "Print your current working directory.", "pwd"},
	.Navigation   = {"navigation", "Move around", "Change to the directory holding WebOS configuration.", "cd /etc"},
	.Listing      = {"listing", "List files", "List the files in /etc.", "ls /etc"},
	.Reading      = {"reading", "Read a file", "Read the message of the day from its file.", "cat /etc/motd"},
	.Quotes       = {"quotes", "Quote a string", "Keep two spaces together inside a single argument.", "echo \"hello  world\""},
	.Filtering    = {"filtering", "Find a line", "Use grep to select the line containing WebOS.", "echo WebOS | grep WebOS"},
	.Pipeline     = {"pipeline", "Build a pipeline", "Send text through two filters to uppercase and reverse it.", "echo webos | tr upper | rev"},
	.Redirect     = {"redirect", "Redirect input", "Feed a file to cat through standard input.", "cat < /etc/motd"},
	.Variable     = {"variable", "Expand a variable", "Expand the built-in PWD variable.", "echo $PWD"},
	.Substitution = {"substitution", "Substitute a command", "Use the output of pwd as an argument to echo.", "echo $(pwd)"},
	.Condition    = {"condition", "Chain on success", "Print found only if the message of the day exists.", "test -f /etc/motd && echo found"},
	.Background   = {"background", "Start a job", "Let a short sleep run in the background so the prompt stays available.", "sleep 1 &"},
}

// Multiple sessions of the same account may finish different lessons at once.
// Merge with the current stored progress while holding one mutex across the
// read and write so neither session can overwrite the other's completion.
@(private = "file")
g_learn_lock: sync.Mutex

learn_by_id :: proc(id: string) -> (Learn_Lesson, bool) {
	for exercise, lesson in LEARN_EXERCISES {
		if id == exercise.id {
			return lesson, true
		}
	}
	return {}, false
}

learn_parse :: proc(content: string) -> Learn_Progress {
	progress: Learn_Progress
	for line in strings.split_lines(content, context.temp_allocator) {
		if lesson, ok := learn_by_id(strings.trim_space(line)); ok {
			progress += {lesson}
		}
	}
	return progress
}

learn_format :: proc(progress: Learn_Progress, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for lesson in progress {
		strings.write_string(&b, LEARN_EXERCISES[lesson].id)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

@(private = "file")
learn_merge :: proc(user: string, extra: Learn_Progress) -> (Learn_Progress, VFS_Error) {
	if len(user) == 0 {
		return extra, .None
	}
	sync.mutex_lock(&g_learn_lock)
	defer sync.mutex_unlock(&g_learn_lock)

	p := fmt.tprintf("%s/%s", LEARN_DIR, user)
	stored: Learn_Progress
	if content, ok := vfs_read_system(&g_vfs, p); ok {
		stored = learn_parse(content)
	}
	merged := stored | extra
	if merged == stored {
		return merged, .None
	}
	return merged, vfs_write_system(&g_vfs, p, learn_format(merged), private = true)
}

learn_next :: proc(progress: Learn_Progress) -> (Learn_Lesson, bool) {
	for lesson in Learn_Lesson {
		if lesson not_in progress {
			return lesson, true
		}
	}
	return {}, false
}

// Match the lexer output instead of the raw input, so extra spaces between
// arguments are harmless while quoted arguments and operators keep their
// actual shell meaning. The caller has already checked command success.
learn_matches :: proc(lesson: Learn_Lesson, tokens: []Token) -> bool {
	expected, err := shell_lex(LEARN_EXERCISES[lesson].command)
	if err != .None || len(expected) != len(tokens) {
		return false
	}
	for token, i in tokens {
		if token.kind != expected[i].kind || token.text != expected[i].text || token.literal_glob != expected[i].literal_glob {
			return false
		}
	}
	return true
}

@(private = "file")
learn_save :: proc(c: ^Client) {
	user := client_get_user(c, context.temp_allocator)
	merged, err := learn_merge(user, c.learn_progress)
	c.learn_progress = merged
	if err != .None {
		client_sendf(c, "\x1b[33mlearn: progress is retained for this session; account save failed: %s\x1b[0m\r\n", vfs_error_string(err))
		return
	}
	if card(merged) == len(Learn_Lesson) {
		achieve(c, .Student)
	}
}

// Only the executor changes tutorial state. Logout clears session progress;
// login or registration merges anything learned before signing in.
learn_identity_changed :: proc(c: ^Client, user: string) {
	if len(user) == 0 {
		c.learn_progress = {}
		c.learn_active = false
		return
	}
	learn_save(c)
	if c.learn_lesson in c.learn_progress {
		c.learn_active = false
	}
}

@(private = "file")
learn_show_exercise :: proc(c: ^Client) {
	exercise := LEARN_EXERCISES[c.learn_lesson]
	client_sendf(c, "\x1b[1;36m%s\x1b[0m — %s\r\n  \x1b[1m%s\x1b[0m\r\n", exercise.title, exercise.instruction, exercise.command)
}

@(private = "file")
learn_advance :: proc(c: ^Client) {
	lesson, ok := learn_next(c.learn_progress)
	c.learn_active = ok
	if !ok {
		client_send(c, "\x1b[1;92mTutorial complete!\x1b[0m All lessons finished. Run `learn <lesson>` to practise again.\r\n")
		return
	}
	c.learn_lesson = lesson
	learn_show_exercise(c)
}

// Called only for a successful interactive line (or a successfully started
// background job), never from a script, substitution or detached worker.
learn_note_command :: proc(c: ^Client, tokens: []Token) {
	if !c.learn_active || !learn_matches(c.learn_lesson, tokens) {
		return
	}
	lesson := c.learn_lesson
	c.learn_progress += {lesson}
	learn_save(c)
	client_sendf(c, "\x1b[92m✓ %s completed\x1b[0m (%d/%d)\r\n", LEARN_EXERCISES[lesson].title, card(c.learn_progress), len(Learn_Lesson))
	learn_advance(c)
}

cmd_learn :: proc(ctx: ^Cmd_Ctx, args: []string) {
	if ctx.capture != nil || ctx.detached || ctx.script_stop != nil || ctx.in_list {
		errf(ctx, "learn: run directly from the prompt\n")
		return
	}
	if len(args) > 1 {
		errf(ctx, "learn: usage: learn [list|next|stop|lesson]\n")
		return
	}
	c := ctx.client
	learn_save(c)
	if len(args) == 0 || args[0] == "list" {
		outf(ctx, "\x1b[1;36mShell tutorial\x1b[0m — %d/%d lessons completed\n", card(c.learn_progress), len(Learn_Lesson))
		for exercise, lesson in LEARN_EXERCISES {
			mark := lesson in c.learn_progress ? "\x1b[92m✓\x1b[0m" : "\x1b[90m○\x1b[0m"
			outf(ctx, "  %s %-12s %s\n", mark, exercise.id, exercise.title)
		}
		out(ctx, "\nRun each exercise as shown. `learn next` resumes, `learn stop` pauses.\n")
		if len(args) == 0 {
			if c.learn_active {
				learn_show_exercise(c)
			} else {
				learn_advance(c)
			}
		}
		return
	}
	switch args[0] {
	case "next":
		learn_advance(c)
	case "stop":
		c.learn_active = false
		out(ctx, "Tutorial paused. Your completed lessons are retained.\n")
	case:
		lesson, ok := learn_by_id(args[0])
		if !ok {
			errf(ctx, "learn: unknown lesson '%s'; run `learn list`\n", sanitize_text(args[0], 24, context.temp_allocator))
			return
		}
		c.learn_lesson = lesson
		c.learn_active = true
		learn_show_exercise(c)
	}
}
