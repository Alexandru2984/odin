package main

import "core:fmt"
import path "core:path/slashpath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

// ---------------------------------------------------------------------------
// High scores
//
// Kept as ordinary files under /var/games, one per game, owned by the system.
// Everyone can `cat /var/games/snake.scores`, nobody can edit one, and they
// persist with the rest of the filesystem — no second storage format, and
// the leaderboard is just another thing the shell can grep.
//
// One line per entry: "<score>\t<name>\t<unix time>". Only the server writes
// these, but they are parsed defensively anyway: a snapshot is a file on disk.
// ---------------------------------------------------------------------------

SCORES_DIR      :: "/var/games"
SCORES_KEPT     :: 10
SCORE_NAME_MAX  :: MAX_NAME_LEN

Score :: struct {
	value: int,
	name:  string, // borrowed from the caller's allocator
	at:    i64,
}

// Serialises record operations so two players finishing at once cannot both
// read the old table and each write back a version missing the other.
@(private = "file")
g_scores_lock: sync.Mutex

scores_path :: proc(game: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/%s.scores", SCORES_DIR, game, allocator = allocator)
}

// The table for one game, best first.
scores_read :: proc(game: string, lower_is_better: bool, allocator := context.temp_allocator) -> []Score {
	content, ok := vfs_read(&g_vfs, scores_path(game), "", allocator)
	if !ok {
		return nil
	}
	return scores_parse(content, lower_is_better, allocator)
}

scores_parse :: proc(content: string, lower_is_better: bool, allocator := context.temp_allocator) -> []Score {
	out := make([dynamic]Score, allocator)
	for line in strings.split_lines(content, allocator) {
		fields := strings.split(line, "\t", allocator)
		if len(fields) != 3 {
			continue
		}
		value, v_ok := strconv.parse_int(fields[0])
		at, t_ok := strconv.parse_i64(fields[2])
		name := sanitize_text(fields[1], SCORE_NAME_MAX, allocator)
		if !v_ok || !t_ok || len(name) == 0 || value < 0 {
			continue
		}
		append(&out, Score{value = value, name = name, at = at})
		if len(out) >= SCORES_KEPT * 2 {
			break
		}
	}
	scores_sort(out[:], lower_is_better)
	return out[:]
}

@(private = "file")
scores_sort :: proc(s: []Score, lower_is_better: bool) {
	// Ties go to whoever got there first.
	if lower_is_better {
		slice.stable_sort_by(s, proc(a, b: Score) -> bool {
			return a.value < b.value || (a.value == b.value && a.at < b.at)
		})
	} else {
		slice.stable_sort_by(s, proc(a, b: Score) -> bool {
			return a.value > b.value || (a.value == b.value && a.at < b.at)
		})
	}
}

// Records a result. Returns its 1-based rank in the table, or 0 if it did not
// make the table.
scores_record :: proc(game: string, name: string, value: int, lower_is_better: bool) -> int {
	if value < 0 || len(name) == 0 {
		return 0
	}

	sync.mutex_lock(&g_scores_lock)
	defer sync.mutex_unlock(&g_scores_lock)

	entry := Score {
		value = value,
		name  = sanitize_text(name, SCORE_NAME_MAX, context.temp_allocator),
		at    = unix_now(),
	}
	table, rank := scores_insert(scores_read(game, lower_is_better), entry, lower_is_better)
	if rank == 0 {
		return 0
	}
	if vfs_write_system(&g_vfs, scores_path(game), scores_format(table)) != .None {
		return 0
	}
	return rank
}

// Places `entry` in a table, keeping the best SCORES_KEPT. rank is its 1-based
// place, or 0 when it did not make the cut (and the table is unchanged).
scores_insert :: proc(
	existing: []Score,
	entry: Score,
	lower_is_better: bool,
	allocator := context.temp_allocator,
) -> (
	table: []Score,
	rank: int,
) {
	all := make([dynamic]Score, 0, len(existing) + 1, allocator)
	append(&all, ..existing)
	append(&all, entry)
	// The newcomer is last, and the sort is stable with ties going to the
	// earlier time, so an equal older score stays ahead of it.
	scores_sort(all[:], lower_is_better)

	kept := all[:min(len(all), SCORES_KEPT)]
	// An identical entry from the same second belongs after all existing
	// copies, as it was appended last before the stable sort.
	rank = 0
	for s, i in all {
		if s.at == entry.at && s.value == entry.value && s.name == entry.name {
			rank = i + 1
		}
	}
	if rank > 0 && rank <= len(kept) {
		return kept, rank
	}
	return existing, 0
}

scores_format :: proc(table: []Score, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for s, i in table {
		if i >= SCORES_KEPT {
			break
		}
		fmt.sbprintf(&b, "%d\t%s\t%d\n", s.value, s.name, s.at)
	}
	return strings.to_string(b)
}

// The best score `name` holds in a game, or -1.
scores_best_for :: proc(game: string, name: string, lower_is_better: bool) -> int {
	for s in scores_read(game, lower_is_better) {
		if strings.equal_fold(s.name, name) {
			return s.value // sorted, so the first is the best
		}
	}
	return -1
}

// ---------------------------------------------------------------------------
// `scores`
// ---------------------------------------------------------------------------

Game_Board :: struct {
	id:              string,
	title:           string,
	unit:            string,
	lower_is_better: bool,
}

@(rodata)
GAME_BOARDS := [?]Game_Board {
	{"snake", "snake", "points", false},
	{"typer", "typer", "wpm", false},
	{"mines", "mines 16x16", "seconds", true},
	{"mines9", "mines 9x9", "seconds", true},
}

cmd_scores :: proc(ctx: ^Cmd_Ctx, args: []string) {
	want := ""
	if len(args) > 0 {
		want = strings.to_lower(args[0], context.temp_allocator)
	}

	shown := 0
	for board in GAME_BOARDS {
		if len(want) > 0 && board.id != want {
			continue
		}
		shown += 1
		table := scores_read(board.id, board.lower_is_better)
		outf(ctx, "\x1b[1;33m%s\x1b[0m \x1b[90m(%s, %s best)\x1b[0m\n", board.title, board.unit,
			board.lower_is_better ? "lowest" : "highest")
		if len(table) == 0 {
			out(ctx, "  \x1b[90mno scores yet — be the first\x1b[0m\n\n")
			continue
		}
		for s, i in table {
			if i >= SCORES_KEPT {
				break
			}
			medal: string
			switch i {
			case 0:
				medal = "\x1b[93m 1\x1b[0m"
			case 1:
				medal = "\x1b[37m 2\x1b[0m"
			case 2:
				medal = "\x1b[33m 3\x1b[0m"
			case:
				medal = fmt.tprintf("\x1b[90m%s\x1b[0m", pad_int(i + 1, 2))
			}
			outf(
				ctx,
				" %s%s  %-*s \x1b[90m%s\x1b[0m\n",
				medal,
				pad_int(s.value, 6),
				SCORE_NAME_MAX,
				s.name,
				format_timestamp(s.at),
			)
		}
		out(ctx, "\n")
	}

	if shown == 0 {
		errf(ctx, "scores: no game called '%s' (snake, typer, mines, mines9)\n",
			sanitize_text(want, 20, context.temp_allocator))
	}
}

// ---------------------------------------------------------------------------
// System-owned files
// ---------------------------------------------------------------------------

// Directories the server itself writes into. Created at boot because a
// snapshot from an older release will not contain them.
@(rodata)
SYSTEM_DIRS := [?]string{"/var", "/var/games", "/var/log", "/var/achievements", LEARN_DIR}

ensure_system_dirs :: proc() {
	for d in SYSTEM_DIRS {
		vfs_mkdir_system(&g_vfs, d)
	}
}

// Creates a system-owned directory if it does not exist. Never fails loudly:
// a missing one only means the feature using it reports nothing.
vfs_mkdir_system :: proc(vfs: ^VFS, p: string) {
	sync.mutex_lock(&vfs.lock)
	defer sync.mutex_unlock(&vfs.lock)

	if p in vfs.entries {
		return
	}
	if len(vfs.entries) >= VFS_MAX_ENTRIES {
		return
	}
	parent := path.dir(p, context.temp_allocator)
	if parent_entry, ok := vfs.entries[parent]; !ok || parent_entry.type != .Directory {
		return
	}
	now := unix_now()
	vfs.entries[strings.clone(p)] = VFS_Entry {
		type     = .Directory,
		owner    = strings.clone(""),
		perm     = .Owner_Only,
		created  = now,
		modified = now,
	}
	usage_add(vfs, usage_key("", p), 1, 0)
	vfs.dirty = true
}
