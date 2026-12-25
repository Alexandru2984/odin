package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"

// ---------------------------------------------------------------------------
// Achievements
//
// Small goals that walk a visitor through what the shell can do: a pipeline,
// a script, a background job, the editor, the games. Earning one prints a
// notice once; `achievements` lists them all.
//
// A guest's achievements live in the session and are folded into the account
// when they register or log in, so nothing earned before signing up is lost.
// An account's are kept in /var/achievements/<name>, a system-owned file like
// the leaderboards: anyone can read it, nobody can edit it.
//
// The set itself sits under state_lock because a background job can earn one
// on its own thread. The notice is printed by the executor between commands
// (achievements_flush), never from the middle of one, so it lands above the
// prompt instead of inside some other command's output.
// ---------------------------------------------------------------------------

ACHIEVEMENTS_DIR :: "/var/achievements"

Achievement :: enum u8 {
	Registered,
	Piper,
	Scripter,
	Multitasker,
	Social,
	Mailman,
	Editor,
	Explorer,
	Stylist,
	Red_Pill,
	Snake_Player,
	Snake_Master,
	Mine_Sweeper,
	Speed_Typist,
	Student,
	Guestbook,
}

Achievements :: bit_set[Achievement]

Achievement_Info :: struct {
	id:    string, // stable: it is what the file on disk stores
	title: string,
	how:   string,
}

@(rodata)
ACHIEVEMENT_INFO := [Achievement]Achievement_Info {
	.Registered   = {"registered", "Card carrier", "create an account with register"},
	.Piper        = {"piper", "Plumber", "run a pipeline of three or more commands"},
	.Scripter     = {"scripter", "Automator", "run a script with sh"},
	.Multitasker  = {"multitasker", "Multitasker", "start a background job with &"},
	.Social       = {"social", "Hello, world", "say something with wall, msg or me"},
	.Mailman      = {"mailman", "Postman", "leave someone mail"},
	.Editor       = {"editor", "Wordsmith", "save a file in the editor"},
	.Explorer     = {"explorer", "Explorer", "cd into ten different directories"},
	.Stylist      = {"stylist", "Stylist", "change the theme"},
	.Red_Pill     = {"red_pill", "Red pill", "run the matrix"},
	.Snake_Player = {"snake", "Charmer", "score points in snake"},
	.Snake_Master = {"snake_master", "Ouroboros", "score 200 in snake"},
	.Mine_Sweeper = {"mines", "Sapper", "clear a minefield"},
	.Speed_Typist = {"typist", "Speed typist", "type 60 wpm with 90% accuracy"},
	.Student      = {"student", "Graduate", "finish every lesson in learn"},
	.Guestbook    = {"guestbook", "Signed", "sign the guestbook"},
}

// How many distinct directories Explorer needs.
EXPLORER_DIRS :: 10

// Serialises the read-modify-write of one account's file, so two sessions of
// the same account earning at once cannot each write back a set missing the
// other's.
@(private = "file")
g_achievements_lock: sync.Mutex

achievement_by_id :: proc(id: string) -> (Achievement, bool) {
	for info, a in ACHIEVEMENT_INFO {
		if info.id == id {
			return a, true
		}
	}
	return {}, false
}

achievements_path :: proc(user: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/%s", ACHIEVEMENTS_DIR, user, allocator = allocator)
}

// What an account has earned, and when (unix seconds, 0 if unknown).
achievements_read :: proc(user: string) -> (set: Achievements, when_: [Achievement]i64) {
	if len(user) == 0 {
		return
	}
	content, ok := vfs_read(&g_vfs, achievements_path(user), "", context.temp_allocator)
	if !ok {
		return
	}
	return achievements_parse(content)
}

achievements_parse :: proc(content: string) -> (set: Achievements, when_: [Achievement]i64) {
	for line in strings.split_lines(content, context.temp_allocator) {
		id, _, at_text := strings.partition(line, "\t")
		a, known := achievement_by_id(strings.trim_space(id))
		if !known {
			continue // an id from a newer release, or junk: ignore, keep the rest
		}
		set += {a}
		if at, at_ok := strconv.parse_i64(strings.trim_space(at_text)); at_ok && at > 0 {
			when_[a] = at
		}
	}
	return
}

// Adds `extra` to what the account's file holds. Returns the previous set so
// sessions of the same account do not both announce an achievement.
@(private = "file")
achievements_store :: proc(user: string, extra: Achievements) -> (Achievements, bool) {
	if len(user) == 0 {
		return {}, true
	}
	sync.mutex_lock(&g_achievements_lock)
	defer sync.mutex_unlock(&g_achievements_lock)

	have, when_ := achievements_read(user)
	if extra <= have {
		return have, true
	}
	return have, vfs_write_system(&g_vfs, achievements_path(user), achievements_format(have, when_, extra, unix_now())) == .None
}

// The file for `have` plus `extra`, keeping the dates already known and
// stamping the new ones with `now`.
achievements_format :: proc(
	have: Achievements,
	when_: [Achievement]i64,
	extra: Achievements,
	now: i64,
	allocator := context.temp_allocator,
) -> string {
	b := strings.builder_make(allocator)
	for info, a in ACHIEVEMENT_INFO {
		if a not_in have && a not_in extra {
			continue
		}
		at := when_[a]
		if a not_in have || at <= 0 {
			at = now
		}
		fmt.sbprintf(&b, "%s\t%d\n", info.id, at)
	}
	return strings.to_string(b)
}

// Records an achievement for the session. Safe from any thread.
achieve :: proc(c: ^Client, a: Achievement, job_user := "", detached := false) {
	sync.mutex_lock(&c.state_lock)
	if detached && c.user != job_user {
		// A job retains the identity with which it was started, even if the
		// session has since switched to a different account.
		sync.mutex_unlock(&c.state_lock)
		achievements_store(job_user, {a})
		return
	}
	if a in c.achieved {
		sync.mutex_unlock(&c.state_lock)
		return
	}
	// The store only touches the in-memory VFS. Keep the identity and local
	// set stable through its atomic read/merge so simultaneous completions
	// cannot announce the same account achievement twice.
	stored, saved := achievements_store(c.user, c.achieved + {a})
	c.achieved |= stored + {a}
	if a not_in stored {
		c.achieve_new += {a}
	}
	sync.mutex_unlock(&c.state_lock)

	if !saved {
		client_send_notice(c, "\x1b[33machievements could not be saved to the account\x1b[0m\r\n")
	}
}

// Called when the session's identity changes. Logging in folds what was
// earned as a guest into the account and takes on what the account already
// had; logging out leaves a fresh guest with nothing, since what was earned
// belongs to the account.
achievements_identity_changed :: proc(c: ^Client, user: string) {
	if len(user) == 0 {
		return
	}

	sync.mutex_lock(&c.state_lock)
	earned := c.achieved
	sync.mutex_unlock(&c.state_lock)

	stored, saved := achievements_store(user, earned)
	if !saved {
		client_send_notice(c, "\x1b[33machievements could not be saved to the account\x1b[0m\r\n")
	}

	sync.mutex_lock(&c.state_lock)
	c.achieved |= stored | earned
	sync.mutex_unlock(&c.state_lock)
}

// Prints any achievement earned since the last call. Executor thread only.
achievements_flush :: proc(c: ^Client) {
	sync.mutex_lock(&c.state_lock)
	fresh := c.achieve_new
	c.achieve_new = {}
	guest := len(c.user) == 0
	total := card(c.achieved)
	sync.mutex_unlock(&c.state_lock)

	if fresh == {} {
		return
	}
	b := strings.builder_make(context.temp_allocator)
	for a in fresh {
		info := ACHIEVEMENT_INFO[a]
		fmt.sbprintf(&b, "\x1b[1;93m★ achievement unlocked:\x1b[0m \x1b[1m%s\x1b[0m \x1b[90m— %s (%d/%d)\x1b[0m\r\n",
			info.title, info.how, total, len(Achievement))
	}
	if guest && total == card(fresh) {
		// The first one a guest earns: the moment to say how to keep it.
		strings.write_string(&b, "\x1b[90m  guests keep these until they disconnect — \x1b[36mregister\x1b[90m to keep them for good\x1b[0m\r\n")
	}
	client_send_notice(c, strings.to_string(b))
}

// Explorer: counts distinct directories entered with cd. Executor thread only
// (cd is a session command and never runs in a background job).
achievements_note_dir :: proc(c: ^Client, dir: string) {
	if Achievement.Explorer in client_achievements(c) {
		return
	}
	h := fnv32a(dir)
	for i in 0 ..< c.dirs_seen_n {
		if c.dirs_seen[i] == h {
			return
		}
	}
	if c.dirs_seen_n < len(c.dirs_seen) {
		c.dirs_seen[c.dirs_seen_n] = h
		c.dirs_seen_n += 1
	}
	if c.dirs_seen_n >= EXPLORER_DIRS {
		achieve(c, .Explorer)
	}
}

client_achievements :: proc(c: ^Client) -> Achievements {
	sync.mutex_lock(&c.state_lock)
	defer sync.mutex_unlock(&c.state_lock)
	return c.achieved
}

@(private = "file")
fnv32a :: proc(s: string) -> u32 {
	h: u32 = 2166136261
	for i in 0 ..< len(s) {
		h ~= u32(s[i])
		h *= 16777619
	}
	return h
}

// ---------------------------------------------------------------------------
// `achievements [user]`
// ---------------------------------------------------------------------------

cmd_achievements :: proc(ctx: ^Cmd_Ctx, args: []string) {
	set: Achievements
	when_: [Achievement]i64
	whose := "your"

	if len(args) > 0 {
		canon := auth_canonical(args[0], context.temp_allocator)
		if !auth_exists(&g_users, canon) {
			errf(ctx, "achievements: no account named '%s'\n", sanitize_text(args[0], MAX_NAME_LEN, context.temp_allocator))
			return
		}
		set, when_ = achievements_read(canon)
		whose = fmt.tprintf("%s's", canon)
	} else {
		set = client_achievements(ctx.client)
		user := client_get_user(ctx.client, context.temp_allocator)
		if len(user) > 0 {
			stored: Achievements
			stored, when_ = achievements_read(user)
			set |= stored
		}
	}

	n := card(set)
	total := len(Achievement)
	width := 20
	filled := n * width / total
	bar := strings.builder_make(context.temp_allocator)
	for i in 0 ..< width {
		strings.write_string(&bar, i < filled ? "█" : "░")
	}
	outf(ctx, "\x1b[1m%s achievements\x1b[0m  \x1b[93m%s\x1b[0m %d/%d\n\n", whose, strings.to_string(bar), n, total)

	narrow := ctx_is_narrow(ctx)
	for info, a in ACHIEVEMENT_INFO {
		if a in set {
			date := ""
			if when_[a] > 0 && !narrow {
				date = fmt.tprintf("  \x1b[90m%s\x1b[0m", format_timestamp(when_[a]))
			}
			outf(ctx, " \x1b[92m★\x1b[0m \x1b[1m%-14s\x1b[0m %s%s\n", info.title, info.how, date)
		} else {
			outf(ctx, " \x1b[90m☆ %-14s %s\x1b[0m\n", info.title, info.how)
		}
	}
	if len(args) == 0 && !client_is_authed(ctx.client) && n > 0 {
		out(ctx, "\n\x1b[90mas a guest these last until you disconnect — \x1b[36mregister\x1b[90m keeps them\x1b[0m\n")
	}
}
