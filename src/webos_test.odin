package main

import "core:fmt"
import "core:strings"
import "core:testing"

// ---------------------------------------------------------------------------
// Unit tests
//
// `make deploy` runs these before restarting the service, so they are the last
// gate before a change reaches production. They cover the pure logic — parsing,
// validation, escaping — where a mistake is silent rather than obvious, and
// where an error is a security bug rather than a cosmetic one.
//
// Anything needing a live socket is covered by the integration tests instead;
// this file deliberately touches no global state.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Path validation
// ---------------------------------------------------------------------------

@(test)
test_path_validation_rejects_bad_shapes :: proc(t: ^testing.T) {
	testing.expect(t, vfs_validate_path("/") == .None, "root is valid")
	testing.expect(t, vfs_validate_path("/tmp/a.txt") == .None, "ordinary path is valid")

	testing.expect(t, vfs_validate_path("") == .Invalid_Path, "empty path rejected")
	testing.expect(t, vfs_validate_path("relative") == .Invalid_Path, "relative path rejected")

	// A control character in a path would be re-emitted into other terminals
	// by `ls`, so it must never reach the filesystem.
	testing.expect(t, vfs_validate_path("/tmp/a\x1b[31mb") == .Invalid_Path, "escape rejected")
	testing.expect(t, vfs_validate_path("/tmp/a\nb") == .Invalid_Path, "newline rejected")

	long := strings.repeat("a", VFS_MAX_PATH_LEN + 10, context.temp_allocator)
	deep := strings.concatenate({"/", long}, context.temp_allocator)
	testing.expect(t, vfs_validate_path(deep) != .None, "over-long path rejected")
}

@(test)
test_resolve_path_cannot_escape_root :: proc(t: ^testing.T) {
	// "/.." resolves to "/", so no amount of parent references escapes.
	cases := [?]string{"..", "../..", "../../../../etc/passwd", "a/../..", "./../.."}

	for target in cases {
		got := vfs_resolve_path("/tmp", target, context.temp_allocator)
		testing.expect(
			t,
			strings.has_prefix(got, "/"),
			"resolved path stays absolute",
		)
		testing.expect(
			t,
			!strings.contains(got, ".."),
			"resolved path has no parent references left",
		)
	}

	testing.expect_value(t, vfs_resolve_path("/tmp", "..", context.temp_allocator), "/")
	testing.expect_value(t, vfs_resolve_path("/tmp", "a/b", context.temp_allocator), "/tmp/a/b")
	testing.expect_value(t, vfs_resolve_path("/tmp", "/etc", context.temp_allocator), "/etc")
}

// ---------------------------------------------------------------------------
// Untrusted text
// ---------------------------------------------------------------------------

@(test)
test_websocket_origin_is_fail_closed :: proc(t: ^testing.T) {
	testing.expect(t, origin_allowed("https://odin.micutu.com"), "production origin accepted")
	testing.expect(t, !origin_allowed(""), "missing origin rejected")
	testing.expect(t, !origin_allowed("https://evil.example"), "foreign origin rejected")
}

@(test)
test_sanitize_strips_control_sequences :: proc(t: ^testing.T) {
	// This is the boundary that stops one user painting arbitrary output into
	// everyone else's terminal.
	got := sanitize_text("\x1b[2Jhello\x07", 100, context.temp_allocator)
	testing.expect(t, !strings.contains(got, "\x1b"), "escape removed")
	testing.expect(t, !strings.contains(got, "\x07"), "bell removed")
	testing.expect(t, strings.contains(got, "hello"), "ordinary text kept")

	// C1 controls are treated as controls by some terminals too.
	testing.expect(
		t,
		len(sanitize_text("", 100, context.temp_allocator)) == 0,
		"C1 range removed",
	)

	// The cap counts runes, not bytes, so multi-byte text is not cut mid-rune.
	truncated := sanitize_text("ăăăăăă", 3, context.temp_allocator)
	testing.expect_value(t, truncated, "ăăă")
}

@(test)
test_username_validation :: proc(t: ^testing.T) {
	ok_names := [?]string{"alice", "bob99", "a_b", "x-y", "Zed"}
	for name in ok_names {
		valid, _ := validate_username(name)
		testing.expect(t, valid, "ordinary name accepted")
	}

	// Reserved names would let a user impersonate the server in broadcasts.
	bad_names := [?]string {
		"a", // too short
		"root",
		"System", // reserved, case-insensitively
		"admin",
		"has space",
		"has/slash", // would escape its own home directory
		"has.dot",
		"-lead",
		"_lead",
	}
	for name in bad_names {
		valid, _ := validate_username(name)
		testing.expect(t, !valid, "unacceptable name rejected")
	}
}

// ---------------------------------------------------------------------------
// History redaction
// ---------------------------------------------------------------------------

@(test)
test_history_redaction_hides_passwords :: proc(t: ^testing.T) {
	got := redact_for_history("login alice hunter2", context.temp_allocator)
	testing.expect(t, !strings.contains(got, "hunter2"), "password removed")
	testing.expect(t, strings.contains(got, "alice"), "username kept, it is not secret")

	got = redact_for_history("register bob correct horse battery", context.temp_allocator)
	testing.expect(t, !strings.contains(got, "horse"), "multi-word password removed")

	got = redact_for_history("passwd old new", context.temp_allocator)
	testing.expect(t, !strings.contains(got, "new"), "passwd arguments removed")

	// A command that is not a credential command is stored verbatim.
	testing.expect_value(
		t,
		redact_for_history("echo hunter2", context.temp_allocator),
		"echo hunter2",
	)
	// So is a bare credential command, which carries nothing to hide.
	testing.expect_value(t, redact_for_history("login", context.temp_allocator), "login")
}

// Every one of these used to reach `ps -a` — visible to every other session —
// or history with the password intact.
@(test)
test_redaction_covers_every_command_position :: proc(t: ^testing.T) {
	hidden :: proc(t: ^testing.T, line: string, secret: string, loc := #caller_location) {
		got := redact_command_line(line, nil, context.temp_allocator)
		testing.expectf(t, !strings.contains(got, secret), "%q leaked %q as %q", line, secret, got, loc = loc)
	}

	hidden(t, "true && login alice hunter2", "hunter2")
	hidden(t, "echo hi; login alice hunter2", "hunter2")
	hidden(t, "false || register bob s3cretpw", "s3cretpw")
	hidden(t, "echo x | login alice hunter2", "hunter2")
	hidden(t, "login alice hunter2 &", "hunter2")
	hidden(t, "echo $(login alice hunter2)", "hunter2")
	hidden(t, `echo "$(login alice hunter2)"`, "hunter2")
	hidden(t, "LOGIN alice hunter2", "hunter2")
	hidden(t, "'login' alice hunter2", "hunter2")
	// A separator inside a quoted password must not end the command early and
	// expose the rest as if it were the next one.
	hidden(t, "login alice 'pa;ss word'", "ss word")
	hidden(t, "login alice 'pa;ss", "ss")
	// passwd takes two passwords; the old one is no less secret.
	hidden(t, "passwd oldsecret newsecret", "oldsecret")
	// A command word built from a variable could be anything.
	hidden(t, "$CMD alice hunter2", "hunter2")
	// The credential can live in an alias body.
	hidden(t, "alias l='login alice hunter2'", "hunter2")

	// The username is not a secret and stays readable.
	got := redact_command_line("true && login alice hunter2", nil, context.temp_allocator)
	testing.expect(t, strings.contains(got, "login alice"), got)

	// Ordinary lines are untouched, separators and all.
	testing.expect_value(
		t,
		redact_command_line("cat a | grep b && echo 'x;y'", nil, context.temp_allocator),
		"cat a | grep b && echo 'x;y'",
	)
}

@(test)
test_redaction_follows_aliases :: proc(t: ^testing.T) {
	aliases := make(map[string]string, context.temp_allocator)
	aliases["l"] = "login"
	aliases["ll"] = "ls -l"

	got := redact_command_line("l alice hunter2", &aliases, context.temp_allocator)
	testing.expect(t, !strings.contains(got, "hunter2"), got)

	testing.expect_value(
		t,
		redact_command_line("ll /tmp", &aliases, context.temp_allocator),
		"ll /tmp",
	)
}

// ---------------------------------------------------------------------------
// Subtree permissions
// ---------------------------------------------------------------------------

// A private directory protects everything below it, not just its own listing.
@(test)
test_private_directory_hides_its_subtree :: proc(t: ^testing.T) {
	vfs: VFS
	vfs_init(&vfs)
	defer vfs_destroy(&vfs)

	testing.expect_value(t, vfs_mkdir(&vfs, "/tmp/vault", "alice"), VFS_Error.None)
	testing.expect_value(t, vfs_write(&vfs, "/tmp/vault/plan.txt", "topsecret", "alice"), VFS_Error.None)
	testing.expect_value(t, vfs_chmod(&vfs, "/tmp/vault", .Private, "alice"), VFS_Error.None)

	// The owner still sees everything.
	content, ok := vfs_read(&vfs, "/tmp/vault/plan.txt", "alice", context.temp_allocator)
	testing.expect(t, ok && content == "topsecret", "owner reads their own file")

	// Nobody else can read the file, even though the file itself is not private.
	_, ok = vfs_read(&vfs, "/tmp/vault/plan.txt", "bob", context.temp_allocator)
	testing.expect(t, !ok, "file under a private directory is unreadable")
	_, ok = vfs_read(&vfs, "/tmp/vault/plan.txt", "", context.temp_allocator)
	testing.expect(t, !ok, "and unreadable to guests")

	// ...nor learn that it exists, by any route.
	testing.expect(t, !vfs_exists(&vfs, "/tmp/vault/plan.txt", "bob"), "exists answers as bob sees it")
	testing.expect(t, !vfs_exists(&vfs, "/tmp/vault", "bob"), "the private dir is invisible too")
	testing.expect(t, !vfs_is_dir(&vfs, "/tmp/vault", "bob"), "is_dir answers as bob sees it")
	_, stat_ok := vfs_stat(&vfs, "/tmp/vault/plan.txt", "bob", context.temp_allocator)
	testing.expect(t, !stat_ok, "stat hides it")

	walked := vfs_walk(&vfs, "/tmp", "bob", context.temp_allocator)
	for p in walked {
		testing.expect(t, !strings.has_prefix(p, "/tmp/vault"), p)
	}

	// Listing a private directory says the same thing `cd` does.
	_, list_err := vfs_list(&vfs, "/tmp/vault", "bob", context.temp_allocator)
	testing.expect_value(t, list_err, VFS_Error.Not_Found)
	testing.expect_value(t, vfs_can_enter(&vfs, "/tmp/vault", "bob"), VFS_Error.Not_Found)

	// Writes are refused without confirming the path exists.
	testing.expect_value(t, vfs_write(&vfs, "/tmp/vault/plan.txt", "x", "bob"), VFS_Error.Not_Found)
	testing.expect_value(t, vfs_append(&vfs, "/tmp/vault/plan.txt", "x", "bob"), VFS_Error.Not_Found)
	testing.expect_value(t, vfs_rm(&vfs, "/tmp/vault/plan.txt", "bob"), VFS_Error.Not_Found)
	testing.expect_value(t, vfs_mkdir(&vfs, "/tmp/vault/sub", "bob"), VFS_Error.Not_Found)
}

// ---------------------------------------------------------------------------
// Shell lexing
// ---------------------------------------------------------------------------

@(private = "file")
lex_words :: proc(line: string) -> []string {
	tokens, err := shell_lex(line, context.temp_allocator)
	if err != .None {
		return nil
	}
	words := make([dynamic]string, context.temp_allocator)
	for tok in tokens {
		if tok.kind == .Word {
			append(&words, tok.text)
		}
	}
	return words[:]
}

@(test)
test_lexer_honours_quoting :: proc(t: ^testing.T) {
	words := lex_words(`echo "one two" three`)
	testing.expect_value(t, len(words), 3)
	testing.expect_value(t, words[1], "one two")

	// A quoted operator is text, not syntax. If this regresses, `echo "a | b"`
	// starts trying to run a command called b.
	tokens, _ := shell_lex(`echo "a | b"`, context.temp_allocator)
	for tok in tokens {
		testing.expect(t, tok.kind != .Pipe, "pipe inside quotes is not an operator")
	}

	// An unterminated quote is an error rather than a silently truncated line.
	_, err := shell_lex(`echo "unclosed`, context.temp_allocator)
	testing.expect(t, err == .Unterminated_Quote, "unterminated quote reported")
}

@(test)
test_lexer_defers_expansion :: proc(t: ^testing.T) {
	// The lexer must not expand: `$?` has to be substituted when the pipeline
	// runs, not when the line is read, or it reports a stale status.
	words := lex_words("echo $?")
	testing.expect_value(t, len(words), 2)
	testing.expect_value(t, words[1], "$?")

	// Single quotes escape the dollar so the later pass leaves it alone.
	single := lex_words(`echo '$USER'`)
	testing.expect_value(t, len(single), 2)
	testing.expect(t, strings.contains(single[1], "$USER"), "single-quoted text preserved")
	testing.expect(t, strings.has_prefix(single[1], "\\"), "dollar escaped for the later pass")
}

@(test)
test_lexer_finds_operators :: proc(t: ^testing.T) {
	tokens, err := shell_lex("a | b && c || d ; e > f >> g", context.temp_allocator)
	testing.expect(t, err == .None, "operators lex cleanly")

	kinds: [Token_Kind]int
	for tok in tokens {
		kinds[tok.kind] += 1
	}

	testing.expect_value(t, kinds[.Pipe], 1)
	testing.expect_value(t, kinds[.And], 1)
	testing.expect_value(t, kinds[.Or], 1)
	testing.expect_value(t, kinds[.Semi], 1)
	testing.expect_value(t, kinds[.Write], 1)
	testing.expect_value(t, kinds[.Append], 1)
}

// ---------------------------------------------------------------------------
// Filters
//
// A command with a capture buffer and no client is exactly what a pipeline
// stage is, so these run the real handlers with no server behind them.
// ---------------------------------------------------------------------------

@(private = "file")
run_filter :: proc(
	handler: proc(ctx: ^Cmd_Ctx, args: []string),
	stdin: string,
	args: ..string,
) -> string {
	b := strings.builder_make(context.temp_allocator)
	ctx := Cmd_Ctx {
		capture = &b,
		stdin   = stdin,
	}
	handler(&ctx, args)
	return strings.to_string(b)
}

@(test)
test_head_and_tail_accept_the_short_count :: proc(t: ^testing.T) {
	input :: "one\ntwo\nthree\nfour\n"

	// `head -3` is how anyone actually types it. Without the short form the
	// argument falls through and is looked up as a filename.
	testing.expect_value(t, run_filter(cmd_head, input, "-2"), "one\ntwo\n")
	testing.expect_value(t, run_filter(cmd_tail, input, "-1"), "four\n")

	// The long form still works, and so does the default of ten lines.
	testing.expect_value(t, run_filter(cmd_head, input, "-n", "1"), "one\n")
	testing.expect_value(t, run_filter(cmd_head, input), input)

	// A count larger than the input is not an error, it is just everything.
	testing.expect_value(t, run_filter(cmd_head, input, "-99"), input)

	// An unrecognised flag is still ignored when a file follows it, and is
	// only looked up as a path when it stands alone. Both cases need a client
	// to resolve against the VFS, so they live in the integration suite.
}

@(test)
test_grep_does_not_number_lines_by_default :: proc(t: ^testing.T) {
	input :: "alpha\nbeta\ngamma\n"

	// Numbering used to be on by default, which fed "2: beta" to the next
	// stage of every pipeline instead of "beta".
	testing.expect_value(t, run_filter(cmd_grep, input, "beta"), "beta\n")
	testing.expect_value(t, run_filter(cmd_grep, input, "-n", "beta"), "2: beta\n")

	testing.expect_value(t, run_filter(cmd_grep, input, "-v", "beta"), "alpha\ngamma\n")
	testing.expect_value(t, run_filter(cmd_grep, input, "-c", "a"), "3\n")
	testing.expect_value(t, run_filter(cmd_grep, input, "-i", "BETA"), "beta\n")
}

@(test)
test_cowsay_and_banner_read_a_pipe :: proc(t: ^testing.T) {
	// `fortune | cowsay` is the entire reason cowsay exists.
	testing.expect(
		t,
		strings.contains(run_filter(cmd_cowsay, "hi world\n"), "< hi world >"),
		"piped text is what the cow says",
	)

	// Arguments win over stdin, and the bare command still has something to say.
	testing.expect(
		t,
		strings.contains(run_filter(cmd_cowsay, "piped", "typed"), "< typed >"),
		"arguments take precedence over the pipe",
	)
	testing.expect(t, strings.contains(run_filter(cmd_cowsay, ""), "< moo >"), "default kept")

	// The bar is sized in runes; a byte-sized one runs off the end under
	// non-ASCII text and the bubble stops lining up. The bar line is one
	// shorter than the text line by construction: " ---" against "< x >".
	cow := run_filter(cmd_cowsay, "ăăă\n")
	lines := strings.split_lines(cow, context.temp_allocator)
	testing.expect(t, len(lines) > 2, "cow rendered")
	testing.expect_value(
		t,
		strings.rune_count(lines[0]),
		strings.rune_count(lines[1]) - 1,
	)
	testing.expect_value(t, lines[0], lines[2])

	testing.expect(
		t,
		strings.contains(run_filter(cmd_banner, "hi\n"), "#"),
		"banner renders piped text",
	)
	testing.expect(
		t,
		strings.contains(run_filter(cmd_banner, ""), "usage"),
		"banner with nothing at all still explains itself",
	)
}

// ---------------------------------------------------------------------------
// Globbing
//
// The matcher is pure, so the fiddly parts get tested here rather than through
// a live filesystem.
// ---------------------------------------------------------------------------

@(test)
test_glob_star_and_question :: proc(t: ^testing.T) {
	testing.expect(t, glob_match_segment("*", "anything"), "bare star matches")
	testing.expect(t, glob_match_segment("*", ""), "star matches empty")
	testing.expect(t, glob_match_segment("*.txt", "notes.txt"), "suffix pattern")
	testing.expect(t, !glob_match_segment("*.txt", "notes.md"), "wrong suffix")
	testing.expect(t, glob_match_segment("a*c", "abc"), "star in the middle")
	testing.expect(t, glob_match_segment("a*c", "ac"), "star may match nothing")
	testing.expect(t, glob_match_segment("*b*", "abc"), "two stars")

	testing.expect(t, glob_match_segment("?", "a"), "question matches one")
	testing.expect(t, !glob_match_segment("?", ""), "question needs one")
	testing.expect(t, !glob_match_segment("?", "ab"), "question is exactly one")
	testing.expect(t, glob_match_segment("a?c.txt", "abc.txt"), "question in context")

	// The pathological case the iterative matcher exists for. A recursive
	// implementation takes exponential time on this; this must simply answer.
	testing.expect(
		t,
		!glob_match_segment("a*a*a*a*a*a*a*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
		"no catastrophic backtracking",
	)
}

@(test)
test_glob_character_classes :: proc(t: ^testing.T) {
	testing.expect(t, glob_match_segment("[abc]", "b"), "class member")
	testing.expect(t, !glob_match_segment("[abc]", "d"), "non-member")
	testing.expect(t, glob_match_segment("[a-z]", "q"), "range")
	testing.expect(t, !glob_match_segment("[a-z]", "Q"), "range is case sensitive")
	testing.expect(t, glob_match_segment("[!a]", "b"), "negated class")
	testing.expect(t, !glob_match_segment("[!a]", "a"), "negated class excludes")
	testing.expect(t, glob_match_segment("file[0-9].txt", "file7.txt"), "class in context")
	testing.expect(t, !glob_match_segment("file[0-9].txt", "filex.txt"), "class rejects")

	// An unterminated class is a literal '[', as in a real shell.
	testing.expect(t, glob_match_segment("[abc", "[abc"), "unterminated class is literal")
}

@(test)
test_glob_leaves_dotfiles_alone :: proc(t: ^testing.T) {
	// The rule that stops `rm *` taking the dotfiles with it.
	testing.expect(t, !glob_match_segment("*", ".config"), "star skips a leading dot")
	testing.expect(t, !glob_match_segment("?config", ".config"), "question skips it too")
	testing.expect(t, !glob_match_segment("[.]config", ".config"), "a class does not count")

	// Asked for by name, it matches.
	testing.expect(t, glob_match_segment(".*", ".config"), "an explicit dot matches")
	testing.expect(t, glob_match_segment(".config", ".config"), "exact name matches")

	// A dot anywhere else is an ordinary character.
	testing.expect(t, glob_match_segment("*.txt", "notes.txt"), "inner dot is ordinary")
}

@(test)
test_glob_paths_match_segment_by_segment :: proc(t: ^testing.T) {
	testing.expect(t, glob_match_path("/tmp/*.txt", "/tmp/a.txt"), "one level")
	testing.expect(t, !glob_match_path("/tmp/*.txt", "/tmp/sub/a.txt"), "star does not cross /")
	testing.expect(t, glob_match_path("/home/*/mail", "/home/alice/mail"), "middle segment")
	testing.expect(t, !glob_match_path("/home/*/mail", "/home/alice/mail/1"), "depth must agree")
	testing.expect(t, !glob_match_path("/home/*", "/home"), "pattern is longer")
}

@(test)
test_glob_magic_detection :: proc(t: ^testing.T) {
	// Words without magic take the fast path and must never be treated as
	// patterns — every command name goes through this.
	testing.expect(t, !has_glob_magic("ls"), "plain word")
	testing.expect(t, !has_glob_magic("/home/alice/notes.txt"), "plain path")
	testing.expect(t, has_glob_magic("*.txt"), "star")
	testing.expect(t, has_glob_magic("a?b"), "question")
	testing.expect(t, has_glob_magic("[ab]"), "class")
}

// ---------------------------------------------------------------------------
// Command substitution
// ---------------------------------------------------------------------------

@(test)
test_lexer_keeps_substitutions_whole :: proc(t: ^testing.T) {
	// The inner text is a command line of its own. If the lexer tokenised it,
	// the pipe below would split the outer line into two stages.
	words := lex_words(`echo $(cat f | wc -l)`)
	testing.expect_value(t, len(words), 2)
	testing.expect_value(t, words[1], "$(cat f | wc -l)")

	// Nesting, and parentheses inside quotes, both have to be tracked.
	nested := lex_words(`echo $(echo $(date))`)
	testing.expect_value(t, len(nested), 2)
	testing.expect_value(t, nested[1], "$(echo $(date))")

	quoted := lex_words(`echo $(echo "a)b")`)
	testing.expect_value(t, len(quoted), 2)
	testing.expect_value(t, quoted[1], `$(echo "a)b")`)

	// An unclosed substitution is a syntax error, not a silently truncated line.
	_, err := shell_lex(`echo $(cat f`, context.temp_allocator)
	testing.expect(t, err == .Unterminated_Substitution, "unterminated $( reported")

	// A lone dollar followed by something else is still ordinary text.
	plain := lex_words(`echo $ (x)`)
	testing.expect(t, len(plain) >= 2, "bare dollar survives")
}

@(test)
test_lexer_finds_input_redirection :: proc(t: ^testing.T) {
	tokens, err := shell_lex("wc -l < file.txt", context.temp_allocator)
	testing.expect(t, err == .None, "input redirection lexes")

	kinds: [Token_Kind]int
	for tok in tokens {
		kinds[tok.kind] += 1
	}
	testing.expect_value(t, kinds[.Read], 1)
	testing.expect_value(t, kinds[.Word], 3)

	// Quoted, it is text rather than syntax.
	quoted, _ := shell_lex(`echo "a < b"`, context.temp_allocator)
	for tok in quoted {
		testing.expect(t, tok.kind != .Read, "'<' inside quotes is not an operator")
	}
}

// ---------------------------------------------------------------------------
// Client control messages
// ---------------------------------------------------------------------------

@(test)
test_control_size_parsing :: proc(t: ^testing.T) {
	c: Client
	c.cols = DEFAULT_TERM_COLS
	c.rows = DEFAULT_TERM_ROWS

	handle_client_control(&c, transmute([]byte)string(`{"t":"size","cols":100,"rows":40}`))
	testing.expect_value(t, c.cols, 100)
	testing.expect_value(t, c.rows, 40)

	// Out-of-range values are clamped, not trusted: a client claiming 100000
	// columns would otherwise have the server allocate padding to match.
	handle_client_control(&c, transmute([]byte)string(`{"t":"size","cols":99999,"rows":99999}`))
	testing.expect_value(t, c.cols, MAX_TERM_COLS)
	testing.expect_value(t, c.rows, MAX_TERM_ROWS)

	// Anything malformed leaves the previous value alone rather than resetting.
	before := c.cols
	handle_client_control(&c, transmute([]byte)string(`{"t":"size","cols":"80"}`))
	testing.expect_value(t, c.cols, before)
	handle_client_control(&c, transmute([]byte)string(`not json at all`))
	testing.expect_value(t, c.cols, before)
	handle_client_control(&c, transmute([]byte)string(`{"t":"other","cols":30,"rows":10}`))
	testing.expect_value(t, c.cols, before)
}

// ---------------------------------------------------------------------------
// Formatting
// ---------------------------------------------------------------------------

@(test)
test_numbers_pad_with_spaces :: proc(t: ^testing.T) {
	// Odin's fmt pads numeric widths with zeros, so every aligned column goes
	// through these instead. "%6d" would render 42 as "000042".
	testing.expect_value(t, pad_int(42, 6, context.temp_allocator), "    42")
	testing.expect_value(t, pad_int_left(42, 6, context.temp_allocator), "42    ")
	testing.expect_value(t, pad_int(1234567, 3, context.temp_allocator), "1234567")
}

@(test)
test_human_size :: proc(t: ^testing.T) {
	testing.expect_value(t, human_size(0, context.temp_allocator), "0B")
	testing.expect_value(t, human_size(512, context.temp_allocator), "512B")
	testing.expect_value(t, human_size(1024, context.temp_allocator), "1.0K")
	testing.expect_value(t, human_size(1024 * 1024, context.temp_allocator), "1.0M")
}

@(test)
test_signed_int_parsing :: proc(t: ^testing.T) {
	// `test -1 -lt 0` has to work, and parse_positive_int refuses the sign.
	v, ok := parse_int_signed("-1")
	testing.expect(t, ok, "negative accepted")
	testing.expect_value(t, v, -1)

	v, ok = parse_int_signed("  42 ")
	testing.expect(t, ok, "surrounding space ignored")
	testing.expect_value(t, v, 42)

	for bad in ([?]string{"", "-", "+", "12a", "a12", "1 2", "--1"}) {
		_, bad_ok := parse_int_signed(bad)
		testing.expect(t, !bad_ok, "malformed number rejected")
	}

	// Overflow is refused rather than wrapped into a value that would compare
	// as something absurd.
	_, over := parse_int_signed("99999999999999999999999")
	testing.expect(t, !over, "overflow rejected")
}

@(test)
test_truncate_counts_runes :: proc(t: ^testing.T) {
	testing.expect_value(t, truncate_runes("short", 10, context.temp_allocator), "short")
	testing.expect_value(t, truncate_runes("abcdefgh", 4, context.temp_allocator), "abc…")

	// Multi-byte text must not be cut through the middle of a character, which
	// a byte-based slice would do and render as replacement glyphs.
	got := truncate_runes("ăăăăăă", 4, context.temp_allocator)
	testing.expect_value(t, got, "ăăă…")
	testing.expect_value(t, strings.rune_count(got), 4)
}

@(test)
test_duration_formatting :: proc(t: ^testing.T) {
	testing.expect_value(t, duration_short(0, context.temp_allocator), "0s")
	testing.expect_value(t, duration_short(45, context.temp_allocator), "45s")
	// Zero-padded, because "3m7s" reads as a missing digit in a column.
	testing.expect_value(t, duration_short(187, context.temp_allocator), "3m07s")
	testing.expect_value(t, duration_short(3720, context.temp_allocator), "1h02m")
}

@(test)
test_session_commands_are_refused_in_the_background :: proc(t: ^testing.T) {
	// These mutate state the reader thread owns without a lock, so a detached
	// job must not be allowed to run them.
	session := [?]string{"cd", "export", "login", "logout", "alias", "edit"}
	for name in session {
		testing.expect(t, is_session_command(name), "session command recognised")
	}
	// Everything else is safe to detach: it only touches the VFS, which locks.
	ordinary := [?]string{"ls", "cat", "grep", "sleep", "find", "echo"}
	for name in ordinary {
		testing.expect(t, !is_session_command(name), "ordinary command not restricted")
	}
}

@(test)
test_colour_lookup_never_passes_input_through :: proc(t: ^testing.T) {
	// The colour is interpolated into an escape sequence, so an unknown value
	// must map to "" and be refused rather than reaching the terminal.
	testing.expect_value(t, lookup_color("red"), "31")
	testing.expect_value(t, lookup_color("RED"), "31")
	testing.expect_value(t, lookup_color("31"), "31")
	testing.expect_value(t, lookup_color("0m\x1b[31"), "")
	testing.expect_value(t, lookup_color("nonsense"), "")
}

// ---------------------------------------------------------------------------
// Calendar arithmetic
// ---------------------------------------------------------------------------

@(test)
test_calendar_arithmetic :: proc(t: ^testing.T) {
	// 2024 was a leap year, 2023 and 1900 were not, 2000 was.
	testing.expect_value(t, days_in_month(2024, 2), 29)
	testing.expect_value(t, days_in_month(2023, 2), 28)
	testing.expect_value(t, days_in_month(1900, 2), 28)
	testing.expect_value(t, days_in_month(2000, 2), 29)
	testing.expect_value(t, days_in_month(2024, 4), 30)
}

// ---------------------------------------------------------------------------
// Terminal-bound output
// ---------------------------------------------------------------------------

@(test)
test_string_controls_are_stripped :: proc(t: ^testing.T) {
	// OSC 8 hyperlink, OSC 52 clipboard write, title set, DCS, APC.
	testing.expect_value(t, strip_string_controls("a\x1b]8;;https://evil/\x07link\x1b]8;;\x07b"), "alinkb")
	testing.expect_value(t, strip_string_controls("x\x1b]52;c;cm0gLXJmIH4=\x1b\\y"), "xy")
	testing.expect_value(t, strip_string_controls("\x1b]0;pwned\x07ok"), "ok")
	testing.expect_value(t, strip_string_controls("\x1bPq#0;2;0;0;0\x1b\\done"), "done")
	testing.expect_value(t, strip_string_controls("\x1b_hidden\x1b\\shown"), "shown")
	// An unterminated one swallows the rest instead of staying open.
	testing.expect_value(t, strip_string_controls("safe\x1b]0;never closed"), "safe")
	// 8-bit C1 introducers (U+009D is OSC) go too.
	testing.expect_value(t, strip_string_controls("a\u009d0;t\u009cb"), "a0;tb")

	// Colour and cursor sequences commands emit on purpose are untouched.
	coloured := "\x1b[31merror\x1b[0m \x1b[2J\x1b[H"
	testing.expect_value(t, strip_string_controls(coloured), coloured)
	testing.expect_value(t, strip_string_controls("plain ünïcode ✓"), "plain ünïcode ✓")
}

@(test)
test_sanitize_block_keeps_layout :: proc(t: ^testing.T) {
	got := sanitize_block("line1\n\tindented\x1b[2Jfake\r\nend\x07", context.temp_allocator)
	testing.expect_value(t, got, "line1\n\tindented[2Jfake\nend")
}

// ---------------------------------------------------------------------------
// Authentication lockout
// ---------------------------------------------------------------------------

@(test)
test_auth_lock_backoff :: proc(t: ^testing.T) {
	testing.expect_value(t, auth_lock_seconds(AUTH_LOCK_THRESHOLD - 1), 0)
	testing.expect_value(t, auth_lock_seconds(AUTH_LOCK_THRESHOLD), AUTH_LOCK_BASE_SECONDS)
	testing.expect_value(t, auth_lock_seconds(AUTH_LOCK_THRESHOLD + 1), AUTH_LOCK_BASE_SECONDS * 2)
	// Capped: anyone can type a victim's name, so the lock must stay short.
	testing.expect_value(t, auth_lock_seconds(1000), AUTH_LOCK_MAX_SECONDS)
}

// ---------------------------------------------------------------------------
// Quotas and /tmp expiry
// ---------------------------------------------------------------------------

@(test)
test_guest_pool_is_bounded :: proc(t: ^testing.T) {
	vfs: VFS
	vfs_init(&vfs)
	defer vfs_destroy(&vfs)

	// Guests share one pool, far below the global ceiling.
	big := strings.repeat("x", VFS_MAX_FILE_SIZE, context.temp_allocator)
	written := 0
	last := VFS_Error.None
	for i in 0 ..< VFS_GUEST_MAX_BYTES / VFS_MAX_FILE_SIZE + 4 {
		name := fmt.tprintf("/tmp/fill%d", i)
		last = vfs_write(&vfs, name, big, "")
		if last != .None {
			break
		}
		written += 1
	}
	testing.expect_value(t, last, VFS_Error.Quota_User)
	testing.expect(t, written * VFS_MAX_FILE_SIZE <= VFS_GUEST_MAX_BYTES, "guest pool respected")

	// A registered user still has room after the guests ran out.
	testing.expect_value(t, vfs_write(&vfs, "/tmp/mine", big, "alice"), VFS_Error.None)

	// And their own ceiling is enforced on bytes, not just on entry count.
	alice_err := VFS_Error.None
	for i in 0 ..< VFS_MAX_PER_USER_BYTES / VFS_MAX_FILE_SIZE + 4 {
		alice_err = vfs_write(&vfs, fmt.tprintf("/tmp/a%d", i), big, "alice")
		if alice_err != .None {
			break
		}
	}
	testing.expect_value(t, alice_err, VFS_Error.Quota_User)

	// Deleting returns the space to whoever owned it.
	testing.expect_value(t, vfs_rm(&vfs, "/tmp/fill0", ""), VFS_Error.None)
	testing.expect_value(t, vfs_write(&vfs, "/tmp/again", big, ""), VFS_Error.None)
}

@(test)
test_tmp_sweep_removes_only_stale_entries :: proc(t: ^testing.T) {
	vfs: VFS
	vfs_init(&vfs)
	defer vfs_destroy(&vfs)

	vfs_mkdir(&vfs, "/tmp/old", "")
	vfs_write(&vfs, "/tmp/old/a.txt", "a", "")
	vfs_mkdir(&vfs, "/tmp/mixed", "")
	vfs_write(&vfs, "/tmp/mixed/stale.txt", "s", "")
	vfs_write(&vfs, "/tmp/mixed/fresh.txt", "f", "")
	vfs_write(&vfs, "/pub/keep.txt", "k", "")

	// Age everything, then freshen one file.
	now := unix_now() + TMP_MAX_AGE_SECONDS + 10
	for key, entry in vfs.entries {
		e := entry
		e.modified = 0
		vfs.entries[key] = e
	}
	fresh := vfs.entries["/tmp/mixed/fresh.txt"]
	fresh.modified = now
	vfs.entries["/tmp/mixed/fresh.txt"] = fresh

	removed := vfs_sweep_tmp(&vfs, now)
	testing.expect_value(t, removed, 3) // old/a.txt, old/, mixed/stale.txt

	testing.expect(t, !vfs_exists(&vfs, "/tmp/old", ""), "empty stale dir removed")
	testing.expect(t, vfs_exists(&vfs, "/tmp/mixed/fresh.txt", ""), "fresh file kept")
	testing.expect(t, vfs_exists(&vfs, "/tmp/mixed", ""), "dir holding something fresh kept")
	testing.expect(t, vfs_exists(&vfs, "/tmp", ""), "/tmp itself is never swept")
	testing.expect(t, vfs_exists(&vfs, "/pub/keep.txt", ""), "only /tmp is swept")
}

// ---------------------------------------------------------------------------
// Games: leaderboards, achievements, typing speed
// ---------------------------------------------------------------------------

@(test)
test_scores_parse_sorts_and_skips_junk :: proc(t: ^testing.T) {
	content := "30\tbob\t200\nnot a line\n50\talice\t100\n-4\tneg\t1\n30\tcarol\t150\n\x1b]0;x\x07\t\t\n"
	table := scores_parse(content, false)
	testing.expect_value(t, len(table), 3)
	testing.expect_value(t, table[0].name, "alice")
	// Equal scores: whoever got there first ranks higher.
	testing.expect_value(t, table[1].name, "carol")
	testing.expect_value(t, table[2].name, "bob")

	// Lower is better for a timed game.
	timed := scores_parse("90\tslow\t1\n12\tfast\t2\n", true)
	testing.expect_value(t, timed[0].name, "fast")
}

@(test)
test_scores_insert_ranks_and_caps :: proc(t: ^testing.T) {
	table: []Score
	rank: int
	for i in 0 ..< SCORES_KEPT {
		table, rank = scores_insert(table, Score{value = (i + 1) * 10, name = "p", at = i64(i + 1)}, false)
		testing.expect(t, rank > 0, "an unfilled table takes everything")
	}
	testing.expect_value(t, len(table), SCORES_KEPT)

	// Too low to make a full table: rank 0, table unchanged.
	same, low := scores_insert(table, Score{value = 1, name = "late", at = 999}, false)
	testing.expect_value(t, low, 0)
	testing.expect_value(t, len(same), SCORES_KEPT)

	// A new best goes to the top and pushes the lowest out.
	top, best := scores_insert(table, Score{value = 1000, name = "ace", at = 999}, false)
	testing.expect_value(t, best, 1)
	testing.expect_value(t, len(top), SCORES_KEPT)
	testing.expect_value(t, top[0].name, "ace")
	testing.expect_value(t, top[SCORES_KEPT - 1].value, 20)

	// A tie ranks behind the older score.
	_, tie := scores_insert(table, Score{value = 100, name = "tie", at = 999}, false)
	testing.expect_value(t, tie, 2)
	// Identical scores submitted in the same second rank after existing copies.
	same_entry := Score{value = 10, name = "p", at = 1}
	_, duplicate_rank := scores_insert(table, same_entry, false)
	testing.expect_value(t, duplicate_rank, 0)

	// And the file round-trips.
	again := scores_parse(scores_format(top), false)
	testing.expect_value(t, len(again), SCORES_KEPT)
	testing.expect_value(t, again[0].name, "ace")
}

@(test)
test_achievements_round_trip :: proc(t: ^testing.T) {
	have, when_ := achievements_parse("piper\t100\nnonsense\t5\nsnake\tbad\n\nregistered\t300\n")
	testing.expect(t, have == {.Piper, .Snake_Player, .Registered}, "known ids parsed, unknown skipped")
	testing.expect_value(t, when_[.Piper], 100)
	testing.expect_value(t, when_[.Snake_Player], 0)

	content := achievements_format(have, when_, {.Editor}, 777)
	again, again_when := achievements_parse(content)
	testing.expect(t, again == have + {.Editor}, "merged set written back")
	testing.expect_value(t, again_when[.Piper], 100) // old dates kept
	testing.expect_value(t, again_when[.Editor], 777) // new ones stamped
	testing.expect_value(t, again_when[.Snake_Player], 777) // unknown dates filled

	// Every id is distinct, or the file could not tell two apart.
	for a in Achievement {
		for b in Achievement {
			if a != b {
				testing.expect(t, ACHIEVEMENT_INFO[a].id != ACHIEVEMENT_INFO[b].id, "unique ids")
			}
		}
		back, ok := achievement_by_id(ACHIEVEMENT_INFO[a].id)
		testing.expect(t, ok && back == a, "id maps back")
	}
}

@(test)
test_system_files_do_not_use_the_guest_pool :: proc(t: ^testing.T) {
	vfs: VFS
	vfs_init(&vfs)
	defer vfs_destroy(&vfs)

	guest_before := vfs.per_user[""]
	vfs_mkdir_system(&vfs, "/var")
	vfs_mkdir_system(&vfs, "/var/games")
	testing.expect_value(t, vfs_write_system(&vfs, "/var/games/x.scores", "10\ta\t1\n"), VFS_Error.None)
	testing.expect_value(t, vfs_write_system(&vfs, "/var/games/x.scores", "10\ta\t1\n20\tb\t2\n"), VFS_Error.None)

	guest_after := vfs.per_user[""]
	testing.expect_value(t, guest_after, guest_before)
	sys := vfs.per_user[SYSTEM_USAGE_KEY]
	testing.expect_value(t, sys.entries, 3)
	testing.expect_value(t, sys.bytes, len("10\ta\t1\n20\tb\t2\n"))

	// Readable by anyone, writable by nobody but the server.
	_, readable := vfs_read(&vfs, "/var/games/x.scores", "", context.temp_allocator)
	testing.expect(t, readable, "anyone can read a leaderboard")
	testing.expect(t, vfs_write(&vfs, "/var/games/x.scores", "forged", "") != .None, "guests cannot edit it")
	testing.expect(t, vfs_write(&vfs, "/var/games/x.scores", "forged", "alice") != .None, "users cannot edit it")
	testing.expect(t, vfs_write(&vfs, "/var/games/new.scores", "forged", "alice") != .None, "nor add one")
}

@(test)
test_typer_wpm :: proc(t: ^testing.T) {
	testing.expect_value(t, typer_wpm(300, 60), 60) // 300 chars = 60 words in a minute
	testing.expect_value(t, typer_wpm(150, 30), 60)
	testing.expect_value(t, typer_wpm(0, 10), 0)
	testing.expect_value(t, typer_wpm(100, 0), 0)
	testing.expect(t, typer_wpm(90, 0.01) > TYPER_MAX_WPM, "a paste reads as impossibly fast")
}

@(test)
test_plain_block_drops_whole_sequences :: proc(t: ^testing.T) {
	testing.expect_value(t, plain_block("\x1b[32m+ok\x1b[0m\n", context.temp_allocator), "+ok\n")
	testing.expect_value(t, plain_block("a\x1b]52;c;ZXZpbA==\x07b\tc", context.temp_allocator), "ab\tc")
	testing.expect_value(t, plain_block("x\x1b[2J\x1b[Hy\x1b", context.temp_allocator), "xy")
	testing.expect_value(t, plain_block("half \x1b[12", context.temp_allocator), "half ")
}

@(test)
test_learn_exercises_and_progress :: proc(t: ^testing.T) {
	progress: Learn_Progress
	for exercise, lesson in LEARN_EXERCISES {
		found, ok := learn_by_id(exercise.id)
		testing.expect(t, ok && found == lesson, "lesson identifiers are unique")
		tokens, err := shell_lex(exercise.command)
		testing.expect(t, err == .None && learn_matches(lesson, tokens), "exercise matches real shell tokens")
		next, available := learn_next(progress)
		testing.expect(t, available && next == lesson, "next lesson is the first incomplete one")
		progress += {lesson}
	}
	_, remaining := learn_next(progress)
	testing.expect(t, !remaining, "all lessons completed")
	testing.expect_value(t, learn_parse(learn_format(progress)), progress)
	testing.expect(t, learn_parse("directory\nunknown\nlisting\ndirectory\n") == {.Directory, .Listing}, "unknown and duplicate ids are harmless")
	tokens, _ := shell_lex("  cd   /etc ")
	testing.expect(t, learn_matches(.Navigation, tokens), "spacing does not matter")
	tokens, _ = shell_lex("echo pwd")
	testing.expect(t, !learn_matches(.Directory, tokens), "text alone is not the exercise")
	tokens, _ = shell_lex("pwd; true")
	testing.expect(t, !learn_matches(.Directory, tokens), "a command list is not the exercise")
	tokens, _ = shell_lex("echo hello world")
	testing.expect(t, !learn_matches(.Quotes, tokens), "quoting retains its actual shell meaning")
}

@(test)
test_private_system_progress :: proc(t: ^testing.T) {
	vfs: VFS
	vfs_init(&vfs)
	defer vfs_destroy(&vfs)
	vfs_mkdir_system(&vfs, "/var")
	vfs_mkdir_system(&vfs, LEARN_DIR)
	p := "/var/learn/alice"
	testing.expect_value(t, vfs_write_system(&vfs, p, "navigation\n", private = true), VFS_Error.None)
	users := []string{"", "alice", "bob"}
	for user in users {
		_, readable := vfs_read(&vfs, p, user, context.temp_allocator)
		testing.expect(t, !readable, "account progress is inaccessible through the shell")
		testing.expect(t, vfs_write(&vfs, p, "forged", user) != .None, "account progress cannot be forged")
	}
	stored, ok := vfs_read_system(&vfs, p)
	testing.expect(t, ok && stored == "navigation\n", "server can read the private progress")
	testing.expect_value(t, vfs_write_system(&vfs, p, "navigation\nlisting\n", private = true), VFS_Error.None)
	testing.expect_value(t, vfs_write_system(&vfs, p, "public by accident"), VFS_Error.Permission_Denied)
	_, readable := vfs_read(&vfs, p, "alice", context.temp_allocator)
	testing.expect(t, !readable, "an update keeps the file private")
	testing.expect_value(t, vfs_write_system(&vfs, GUESTBOOK_PATH, "1\talice\tHello\n"), VFS_Error.None)
	_, public_read := vfs_read(&vfs, GUESTBOOK_PATH, "", context.temp_allocator)
	testing.expect(t, public_read, "guestbook signatures are public")
	_, private_read := vfs_read_system(&vfs, GUESTBOOK_PATH)
	testing.expect(t, !private_read, "private reader only accepts private system state")
}

@(test)
test_guestbook_parse_and_edit :: proc(t: ^testing.T) {
	entries := guestbook_parse("20\tAlice\tHello\n10\talice\told\n15\tbob\tHi\x1b[31m\ninvalid\n0\tcharlie\tignored\n50\t../bad\tignored\n")
	testing.expect_value(t, len(entries), 2)
	testing.expect_value(t, entries[0].user, "alice")
	testing.expect_value(t, entries[1].user, "bob")
	testing.expect(t, !strings.contains(entries[1].message, "\x1b"), "stored messages are sanitized")
	modified, result := guestbook_edit(entries, Guestbook_Entry{user = "bob", message = "Updated", at = 30}, false)
	testing.expect_value(t, result, Guestbook_Result.Updated)
	testing.expect_value(t, len(modified), 2)
	testing.expect_value(t, modified[0].message, "Updated")
	testing.expect_value(t, modified[1].user, "alice")
	round_trip := guestbook_parse(guestbook_format(modified))
	testing.expect_value(t, round_trip[0].message, "Updated")
	remaining, removed := guestbook_edit(modified, Guestbook_Entry{user = "bob"}, true)
	testing.expect_value(t, removed, Guestbook_Result.Updated)
	testing.expect_value(t, len(remaining), 1)
	testing.expect_value(t, remaining[0].user, "alice")
	_, missing := guestbook_edit(remaining, Guestbook_Entry{user = "bob"}, true)
	testing.expect_value(t, missing, Guestbook_Result.Missing)
}

@(test)
test_guestbook_capacity :: proc(t: ^testing.T) {
	entries := make([]Guestbook_Entry, GUESTBOOK_MAX_ENTRIES, context.temp_allocator)
	message := strings.repeat("🌍", GUESTBOOK_MAX_MESSAGE, context.temp_allocator)
	for i in 0 ..< len(entries) {
		entries[i] = Guestbook_Entry{user = fmt.tprintf("user%015d", i), message = message, at = 1_767_000_000}
	}
	testing.expect(t, len(guestbook_format(entries)) <= VFS_MAX_FILE_SIZE, "maximum UTF-8 entries fit in one file")
	unchanged, full := guestbook_edit(entries, Guestbook_Entry{user = "newuser", message = "new", at = 100}, false)
	testing.expect_value(t, full, Guestbook_Result.Full)
	testing.expect_value(t, len(unchanged), len(entries))
	testing.expect_value(t, unchanged[GUESTBOOK_MAX_ENTRIES - 1].user, entries[GUESTBOOK_MAX_ENTRIES - 1].user)
	modified, updated := guestbook_edit(entries, Guestbook_Entry{user = entries[0].user, message = "updated", at = 101}, false)
	testing.expect_value(t, updated, Guestbook_Result.Updated)
	testing.expect_value(t, len(modified), GUESTBOOK_MAX_ENTRIES)
	testing.expect_value(t, modified[0].message, "updated")
}
