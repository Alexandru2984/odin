package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"

// A public, server-owned guestbook. Each account owns one signature and may
// update or remove it. Only the server writes the backing file; the shell
// cannot edit another person's entry. The entry and message limits also keep
// the complete book within the ordinary VFS file-size limit, even with UTF-8.

GUESTBOOK_PATH :: "/var/guestbook.tsv"
GUESTBOOK_MAX_ENTRIES :: 100
GUESTBOOK_MAX_MESSAGE :: 120
GUESTBOOK_PAGE_SIZE :: 10

Guestbook_Entry :: struct {
	user:    string,
	message: string,
	at:      i64,
}

Guestbook_Result :: enum {
	Updated,
	Full,
	Missing,
	Storage_Error,
}

@(private = "file")
g_guestbook_lock: sync.Mutex

guestbook_parse :: proc(content: string, allocator := context.temp_allocator) -> []Guestbook_Entry {
	entries := make([dynamic]Guestbook_Entry, allocator)
	seen := make(map[string]bool, allocator)
	defer delete(seen)
	for line in strings.split_lines(content, allocator) {
		fields := strings.split(line, "\t", allocator)
		if len(fields) != 3 {
			continue
		}
		at, ok := strconv.parse_i64(fields[0])
		if !ok || at <= 0 {
			continue
		}
		name := auth_canonical(fields[1], allocator)
		if valid, _ := validate_username(name); !valid || name in seen {
			continue
		}
		message := strings.trim_space(sanitize_text(fields[2], GUESTBOOK_MAX_MESSAGE, allocator))
		if len(message) == 0 {
			continue
		}
		append(&entries, Guestbook_Entry{user = name, message = message, at = at})
		seen[name] = true
		if len(entries) >= GUESTBOOK_MAX_ENTRIES {
			break
		}
	}
	return entries[:]
}

guestbook_format :: proc(entries: []Guestbook_Entry, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for entry in entries {
		fmt.sbprintf(&b, "%d\t%s\t%s\n", entry.at, entry.user, entry.message)
	}
	return strings.to_string(b)
}

@(private = "file")
guestbook_read :: proc() -> []Guestbook_Entry {
	content, ok := vfs_read(&g_vfs, GUESTBOOK_PATH, "", context.temp_allocator)
	if !ok {
		return nil
	}
	return guestbook_parse(content)
}

// Insert a new entry at the front or replace the same user's existing one.
// Removal only touches the caller's entry. A full book retains every existing
// entry instead of silently evicting someone else's signature.
guestbook_edit :: proc(entries: []Guestbook_Entry, entry: Guestbook_Entry, remove: bool, allocator := context.temp_allocator) -> ([]Guestbook_Entry, Guestbook_Result) {
	updated := make([dynamic]Guestbook_Entry, 0, len(entries) + 1, allocator)
	found := false
	if !remove {
		append(&updated, entry)
	}
	for existing in entries {
		if existing.user == entry.user {
			found = true
			continue
		}
		append(&updated, existing)
	}
	if remove && !found {
		return entries, .Missing
	}
	if len(updated) > GUESTBOOK_MAX_ENTRIES {
		return entries, .Full
	}
	return updated[:], .Updated
}

@(private = "file")
guestbook_update :: proc(user, message: string, remove: bool) -> (Guestbook_Result, VFS_Error) {
	sync.mutex_lock(&g_guestbook_lock)
	defer sync.mutex_unlock(&g_guestbook_lock)
	entry := Guestbook_Entry {
		user = user,
		message = message,
		at = unix_now(),
	}
	updated, result := guestbook_edit(guestbook_read(), entry, remove)
	if result != .Updated {
		return result, .None
	}
	if err := vfs_write_system(&g_vfs, GUESTBOOK_PATH, guestbook_format(updated)); err != .None {
		return .Storage_Error, err
	}
	return .Updated, .None
}

@(private = "file")
guestbook_show :: proc(ctx: ^Cmd_Ctx, page: int) {
	entries := guestbook_read()
	pages := max(1, (len(entries) + GUESTBOOK_PAGE_SIZE - 1) / GUESTBOOK_PAGE_SIZE)
	if page < 1 || page > pages {
		errf(ctx, "guestbook: page must be between 1 and %d\n", pages)
		return
	}
	outf(ctx, "\x1b[1;36mGuestbook\x1b[0m — %d/%d signatures, page %d/%d\n", len(entries), GUESTBOOK_MAX_ENTRIES, page, pages)
	if len(entries) == 0 {
		out(ctx, "No signatures yet. Sign in and leave the first one.\n")
	} else {
		start := (page - 1) * GUESTBOOK_PAGE_SIZE
		for entry in entries[start:min(start + GUESTBOOK_PAGE_SIZE, len(entries))] {
			outf(ctx, "\n  \x1b[1m%s\x1b[0m  \x1b[90m%s\x1b[0m\n  %s\n", entry.user, format_timestamp(entry.at), entry.message)
		}
	}
	if page < pages {
		outf(ctx, "\nNext page: guestbook %d\n", page + 1)
	}
	out(ctx, "\nUse `guestbook sign <message>` to sign or update, `guestbook remove` to remove yours.\n")
}

cmd_guestbook :: proc(ctx: ^Cmd_Ctx, args: []string) {
	if len(args) == 0 {
		guestbook_show(ctx, 1)
		return
	}
	remove := args[0] == "remove"
	if args[0] != "sign" && !remove {
		if page, ok := strconv.parse_int(args[0]); ok && len(args) == 1 {
			guestbook_show(ctx, page)
		} else {
			errf(ctx, "guestbook: usage: guestbook [page|sign <message>|remove]\n")
		}
		return
	}
	if ctx.detached || ctx.capture != nil {
		errf(ctx, "guestbook: changes require an interactive session\n")
		return
	}
	if len(ctx.user) == 0 {
		errf(ctx, "guestbook: sign in to manage your signature\n")
		return
	}
	message := ""
	if remove {
		if len(args) != 1 {
			errf(ctx, "guestbook: usage: guestbook remove\n")
			return
		}
	} else {
		clean := sanitize_text(strings.trim_space(join_args(args[1:])), GUESTBOOK_MAX_MESSAGE + 1, context.temp_allocator)
		message = strings.trim_space(clean)
		if len(message) == 0 || strings.rune_count(clean) > GUESTBOOK_MAX_MESSAGE {
			errf(ctx, "guestbook: message must contain 1 to %d characters\n", GUESTBOOK_MAX_MESSAGE)
			return
		}
	}
	if !rate_allow(&ctx.client.rl_broadcast) {
		errf(ctx, "guestbook: too soon, wait %.0fs\n", rate_retry_after(&ctx.client.rl_broadcast))
		return
	}
	result, storage_err := guestbook_update(ctx.user, message, remove)
	switch result {
	case .Updated:
		if remove {
			out(ctx, "Signature removed.\n")
		} else {
			out(ctx, "\x1b[92mSignature saved.\x1b[0m\n")
			achieve(ctx.client, .Guestbook)
		}
	case .Full:
		errf(ctx, "guestbook: the book is full; existing signatures can still be updated or removed\n")
	case .Missing:
		errf(ctx, "guestbook: you have no signature to remove\n")
	case .Storage_Error:
		errf(ctx, "guestbook: %s\n", vfs_error_string(storage_err))
	}
}
