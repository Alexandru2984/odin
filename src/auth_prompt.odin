package main

import "base:intrinsics"
import "core:strings"
import "core:sync"

// ---------------------------------------------------------------------------
// Interactive credential prompts
//
// `login alice hunter2` types the password into a shared terminal in clear
// text, stores it in the session's command history where `history` will print
// it back, and leaves it in the scrollback of whoever is looking at the screen.
// Every one of those is avoidable.
//
// This is the state machine behind the readline-style prompts: a command can
// ask for one value at a time, optionally with echo suppressed, and the line
// editor routes the next submitted line to the command instead of to the
// interpreter.
//
// The typed form still works — it is what a script would use — but it is
// redacted from history and warns that it was visible.
// ---------------------------------------------------------------------------

Ask_State :: enum {
	None,
	Login_User,
	Login_Pass,
	Register_User,
	Register_Pass,
	Register_Confirm,
	Passwd_Old,
	Passwd_New,
	Passwd_Confirm,
}

ask_active :: proc(c: ^Client) -> bool {
	return c.ask_state != .None
}

// Begins collecting one value. `secret` suppresses echo for what is typed.
ask_begin :: proc(c: ^Client, state: Ask_State, label: string, secret: bool) {
	c.ask_state = state

	sync.mutex_lock(&c.state_lock)
	old := c.prompt_label
	c.prompt_label = strings.clone(label)
	c.echo_off = secret
	delete(old)
	// Anything already typed belongs to the previous line, not to the answer.
	clear(&c.line)
	c.cursor = 0
	sync.mutex_unlock(&c.state_lock)
}

// Ends the prompt sequence and wipes anything sensitive it accumulated.
ask_clear :: proc(c: ^Client) {
	c.ask_state = .None

	secure_delete(c.ask_user)
	secure_delete(c.ask_pass)
	c.ask_user = ""
	c.ask_pass = ""

	sync.mutex_lock(&c.state_lock)
	old := c.prompt_label
	c.prompt_label = ""
	c.echo_off = false
	delete(old)
	clear(&c.line)
	c.cursor = 0
	sync.mutex_unlock(&c.state_lock)
}

// Stores a collected value, wiping whatever was there before.
ask_set_user :: proc(c: ^Client, v: string) {
	secure_delete(c.ask_user)
	c.ask_user = strings.clone(v)
}

ask_set_pass :: proc(c: ^Client, v: string) {
	secure_delete(c.ask_pass)
	c.ask_pass = strings.clone(v)
}

// Overwrites a secret before releasing it, so a password is not left sitting in
// freed heap memory for the lifetime of the process. The volatile form is used
// so the write cannot be optimised away as dead.
secure_delete :: proc(s: string) {
	if len(s) == 0 {
		return
	}
	bytes := transmute([]byte)s
	intrinsics.mem_zero_volatile(raw_data(bytes), len(bytes))
	delete(s)
}

// ---------------------------------------------------------------------------
// Driving the machine
// ---------------------------------------------------------------------------

// Consumes one submitted line as the answer to the current prompt.
ask_feed :: proc(c: ^Client, value: string) {
	ctx := Cmd_Ctx {
		client = c,
	}

	// An empty answer at any step abandons the sequence, which is what someone
	// pressing Enter to escape expects.
	if len(strings.trim_space(value)) == 0 {
		ask_clear(c)
		client_send(c, "\x1b[90mcancelled\x1b[0m\r\n")
		return
	}

	switch c.ask_state {
	case .None:
		return

	case .Login_User:
		ask_set_user(c, value)
		ask_begin(c, .Login_Pass, "Password: ", true)

	case .Login_Pass:
		finish_login(&ctx, c.ask_user, value)
		ask_clear(c)

	case .Register_User:
		if ok, reason := validate_username(value); !ok {
			errf(&ctx, "register: %s\n", reason)
			ask_clear(c)
			return
		}
		if auth_exists(&g_users, value) {
			errf(&ctx, "register: %s\n", auth_error_string(.Exists))
			ask_clear(c)
			return
		}
		ask_set_user(c, value)
		ask_begin(c, .Register_Pass, "Password: ", true)

	case .Register_Pass:
		if ok, reason := validate_password(value); !ok {
			errf(&ctx, "register: %s\n", reason)
			ask_clear(c)
			return
		}
		ask_set_pass(c, value)
		ask_begin(c, .Register_Confirm, "Confirm password: ", true)

	case .Register_Confirm:
		if value != c.ask_pass {
			errf(&ctx, "register: passwords do not match\n")
			ask_clear(c)
			return
		}
		finish_register(&ctx, c.ask_user, c.ask_pass)
		ask_clear(c)

	case .Passwd_Old:
		ask_set_pass(c, value)
		ask_begin(c, .Passwd_New, "New password: ", true)

	case .Passwd_New:
		if ok, reason := validate_password(value); !ok {
			errf(&ctx, "passwd: %s\n", reason)
			ask_clear(c)
			return
		}
		// Reuse ask_user to carry the new password through confirmation; it is
		// wiped by ask_clear either way.
		ask_set_user(c, value)
		ask_begin(c, .Passwd_Confirm, "Confirm new password: ", true)

	case .Passwd_Confirm:
		if value != c.ask_user {
			errf(&ctx, "passwd: passwords do not match\n")
			ask_clear(c)
			return
		}
		finish_passwd(&ctx, c.ask_pass, c.ask_user)
		ask_clear(c)
	}
}

// ---------------------------------------------------------------------------
// History redaction
// ---------------------------------------------------------------------------

// Commands whose arguments are credentials. A line starting with one of these
// is recorded without them.
@(rodata)
SECRET_COMMANDS := [?]string{"login", "register", "passwd", "su"}

// Rewrites a history entry so a password typed inline is never stored.
//
// Returns the text to remember. `history` reads back the session's own lines,
// and a shared screen or a shoulder is enough for that to matter.
redact_for_history :: proc(line: string, allocator := context.allocator) -> string {
	return redact_command_line(line, nil, allocator)
}

// Rewrites a command line so no credential typed inline survives it.
//
// This is the text every *other* user can see, not just history: `ps -a` lists
// every session's processes, and a finished one lingers there for a minute.
// The process table used to record the raw line, so `login alice hunter2`
// handed alice's password to anyone who ran `ps -a` within the next 60
// seconds — and the history redaction it sat beside only ever looked at the
// first word, so `true && login alice hunter2` was stored in the clear too.
//
// The scan follows the shell's own idea of where a command starts: the start
// of the line, after `;`, `&&`, `||`, `|` and `&`, and inside `$( )`. Quotes
// are honoured, so a password containing a separator cannot split itself into
// a "next command" that is shown. Anything this cannot resolve is redacted
// rather than shown: a command word built from a variable, an alias that
// expands to a credential command, an `alias` whose body mentions one, and an
// unterminated quote all fail closed.
//
// `aliases` may be nil, in which case alias names are taken at face value.
redact_command_line :: proc(
	line: string,
	aliases: ^map[string]string,
	allocator := context.allocator,
) -> string {
	s := strings.trim_space(line)
	b := strings.builder_make(allocator)

	i := 0
	depth := 0 // open `$(` levels, so `)` only ends a command inside one
	for i < len(s) {
		for i < len(s) && is_blank(s[i]) {
			strings.write_byte(&b, s[i])
			i += 1
		}
		if i >= len(s) {
			break
		}

		// A separator with no command in front of it (`;;`, a leading `|`):
		// copy it and look for the next command.
		if n := redact_separator_len(s, i, depth); n > 0 {
			depth = redact_track_depth(s[i:i + n], depth)
			strings.write_string(&b, s[i:i + n])
			i += n
			continue
		}

		word_end := redact_scan_word(s, i, depth)
		word := s[i:word_end]
		seg_end := redact_segment_end(s, word_end, depth)

		strings.write_string(&b, word)
		switch redact_policy(word, s[word_end:seg_end], aliases) {
		case .Show:
			strings.write_string(&b, s[word_end:seg_end])
		case .Keep_First:
			// login/register: the username is not a secret and is useful to
			// see; whatever follows it is.
			j := word_end
			for j < seg_end && is_blank(s[j]) {
				j += 1
			}
			first_end := min(redact_scan_word(s, j, depth), seg_end)
			k := first_end
			for k < seg_end && is_blank(s[k]) {
				k += 1
			}
			if k < seg_end {
				strings.write_string(&b, s[word_end:first_end])
				strings.write_string(&b, " ********")
				if seg_end < len(s) {
					strings.write_byte(&b, ' ')
				}
			} else {
				strings.write_string(&b, s[word_end:seg_end])
			}
		case .Hide_All:
			if seg_end > word_end && len(strings.trim_space(s[word_end:seg_end])) > 0 {
				strings.write_string(&b, " ********")
				if seg_end < len(s) {
					strings.write_byte(&b, ' ')
				}
			}
		}
		i = seg_end
	}

	return strings.to_string(b)
}

@(private = "file")
Redact_Policy :: enum {
	Show,
	Keep_First, // show the first argument, hide the rest
	Hide_All,
}

@(private = "file")
is_blank :: proc(c: byte) -> bool {
	return c == ' ' || c == '\t'
}

@(private = "file")
is_secret_command :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	for secret in SECRET_COMMANDS {
		if lower == secret {
			return true
		}
	}
	return false
}

// The command word with its quoting removed, the way the lexer will see it.
@(private = "file")
redact_unquote :: proc(word: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(word) {
		c := word[i]
		if c != '\'' && c != '"' && c != '\\' {
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
redact_policy :: proc(word: string, rest: string, aliases: ^map[string]string) -> Redact_Policy {
	name := redact_unquote(word)

	// A command word assembled from a variable or a substitution could be
	// anything, including `login`.
	if strings.contains_any(name, "$`") {
		return .Keep_First
	}

	if aliases != nil {
		if body, ok := aliases[name]; ok {
			first := strings.trim_space(body)
			if sp := strings.index_any(first, " \t"); sp >= 0 {
				first = first[:sp]
			}
			if is_secret_command(redact_unquote(first)) {
				return .Hide_All
			}
		}
	}

	lower := strings.to_lower(name, context.temp_allocator)
	switch lower {
	case "login", "register", "su":
		return .Keep_First
	case "passwd":
		// Both arguments are passwords: the old one is exactly as secret as
		// the new one.
		return .Hide_All
	case "alias":
		// `alias l='login alice hunter2'` carries the credential in its body.
		lowered := strings.to_lower(rest, context.temp_allocator)
		for secret in SECRET_COMMANDS {
			if strings.contains(lowered, secret) {
				return .Hide_All
			}
		}
	}
	return .Show
}

// Length of a command separator at s[i], or 0. `)` only counts while inside a
// `$( )`, so a stray parenthesis in a password does not end the command.
@(private = "file")
redact_separator_len :: proc(s: string, i: int, depth: int) -> int {
	c := s[i]
	switch c {
	case ';', '\n', '`':
		return 1
	case '|', '&':
		if i + 1 < len(s) && s[i + 1] == c {
			return 2
		}
		return 1
	case '$':
		if i + 1 < len(s) && s[i + 1] == '(' {
			return 2
		}
	case ')':
		if depth > 0 {
			return 1
		}
	}
	return 0
}

@(private = "file")
redact_track_depth :: proc(sep: string, depth: int) -> int {
	switch sep {
	case "$(":
		return depth + 1
	case ")":
		return max(depth - 1, 0)
	}
	return depth
}

// End of the word starting at s[i]: the next unquoted blank or separator.
@(private = "file")
redact_scan_word :: proc(s: string, i: int, depth: int) -> int {
	j := i
	quote: byte = 0
	for j < len(s) {
		c := s[j]
		if quote != 0 {
			// Substitution still happens inside double quotes, so a command
			// can start there too.
			if quote == '"' && (c == '`' || (c == '$' && j + 1 < len(s) && s[j + 1] == '(')) {
				break
			}
			if c == quote {
				quote = 0
			} else if c == '\\' && quote == '"' && j + 1 < len(s) {
				j += 1
			}
			j += 1
			continue
		}
		if c == '\'' || c == '"' {
			quote = c
			j += 1
			continue
		}
		if c == '\\' && j + 1 < len(s) {
			j += 2
			continue
		}
		if is_blank(c) || redact_separator_len(s, j, depth) > 0 {
			break
		}
		j += 1
	}
	return j
}

// End of the command that continues at s[i]: the next unquoted separator, or
// the end of the line. An unterminated quote runs to the end, which for a
// credential command means everything after it is hidden.
@(private = "file")
redact_segment_end :: proc(s: string, i: int, depth: int) -> int {
	j := i
	quote: byte = 0
	for j < len(s) {
		c := s[j]
		if quote != 0 {
			// Substitution still happens inside double quotes, so a command
			// can start there too.
			if quote == '"' && (c == '`' || (c == '$' && j + 1 < len(s) && s[j + 1] == '(')) {
				break
			}
			if c == quote {
				quote = 0
			} else if c == '\\' && quote == '"' && j + 1 < len(s) {
				j += 1
			}
			j += 1
			continue
		}
		if c == '\'' || c == '"' {
			quote = c
			j += 1
			continue
		}
		if c == '\\' && j + 1 < len(s) {
			j += 2
			continue
		}
		if redact_separator_len(s, j, depth) > 0 {
			break
		}
		j += 1
	}
	return j
}
