package main

import "core:strings"
import "core:sync"

// ---------------------------------------------------------------------------
// Authentication throttling that survives a reconnect
//
// The only limit on password guessing used to be a token bucket on the
// connection. A new WebSocket is a new bucket, so an attacker simply
// reconnected: nginx admits 20 upgrades a minute per address, each with a
// fresh burst of 5 attempts, which is 100 guesses a minute from one machine
// and as many more as it has addresses. Nothing remembered that a particular
// account was under attack, and every guess spent one of the two Argon2 slots
// that legitimate logins queue behind.
//
// Two memories fix that, both process-wide:
//
//   - per account: consecutive failures lock the name for an exponentially
//     growing interval. Tracked by the name that was typed, whether or not an
//     account exists, so a lockout message is not a username oracle. A locked
//     attempt is refused before any hashing, so a flood stops costing the
//     server memory-hard work.
//   - per address: one budget for every credential check and a much smaller
//     one for creating accounts, shared by every connection from that address.
//     Without the second, MAX_USERS was a fixed pool any one client could
//     drain in under an hour, after which nobody could register at all.
//
// Lockouts are capped and short on purpose. Anyone can type a victim's name,
// so a long lock would trade a guessing attack for a denial of service.
// ---------------------------------------------------------------------------

AUTH_LOCK_THRESHOLD    :: 5   // consecutive failures before the first lock
AUTH_LOCK_BASE_SECONDS :: 30  // first lock; doubles with each further failure
AUTH_LOCK_MAX_SECONDS  :: 600 // never longer than this
AUTH_GUARD_MAX_ENTRIES :: 10_000
AUTH_GUARD_IDLE_SECONDS :: 3600 // entries untouched this long are forgotten

// Every login, register and passwd attempt from one address, across all of
// its connections: 12 a minute sustained, with room for a few typos.
RATE_IP_AUTH_PER_SEC :: 0.2
RATE_IP_AUTH_BURST   :: 10.0

// New accounts per address: three at once, then one every 20 minutes.
RATE_IP_REGISTER_PER_SEC :: 1.0 / 1200.0
RATE_IP_REGISTER_BURST   :: 3.0

@(private = "file")
Account_Failures :: struct {
	failures:     int,
	locked_until: i64,
	last:         i64,
}

@(private = "file")
Ip_Budget :: struct {
	auth:     Rate_Bucket,
	register: Rate_Bucket,
	last:     i64,
}

@(private = "file")
Auth_Guard :: struct {
	lock:     sync.Mutex,
	accounts: map[string]Account_Failures, // canonical name; keys owned
	ips:      map[string]Ip_Budget, // keys owned
}

@(private = "file")
g_guard: Auth_Guard

auth_guard_init :: proc() {
	g_guard.accounts = make(map[string]Account_Failures)
	g_guard.ips = make(map[string]Ip_Budget)
}

Auth_Budget :: enum {
	Credential, // any login, register or passwd check
	Register, // creating an account
}

// Spends one unit of an address's budget. Returns the seconds to wait when
// the budget is exhausted.
auth_guard_ip_allow :: proc(ip: string, kind: Auth_Budget) -> (bool, f64) {
	sync.mutex_lock(&g_guard.lock)
	defer sync.mutex_unlock(&g_guard.lock)

	now := unix_now()
	budget, found := g_guard.ips[ip]
	if !found {
		if len(g_guard.ips) >= AUTH_GUARD_MAX_ENTRIES {
			prune_ips_locked(now)
		}
		if len(g_guard.ips) >= AUTH_GUARD_MAX_ENTRIES {
			// Every slot is in active use. Refusing is the safe answer: the
			// alternative is an address nobody is counting.
			return false, 60
		}
		rate_init(&budget.auth, RATE_IP_AUTH_PER_SEC, RATE_IP_AUTH_BURST)
		rate_init(&budget.register, RATE_IP_REGISTER_PER_SEC, RATE_IP_REGISTER_BURST)
	}
	budget.last = now

	// Spelled out per bucket rather than through a pointer chosen by a
	// ternary with named results. That form refused every first attempt in
	// the release build when called from a connection's executor thread,
	// while passing the same call in a unit test; it was not reduced to a
	// minimal repro, so the plain form stays and test_auth.py guards it.
	allowed := false
	retry_after := 0.0
	switch kind {
	case .Credential:
		allowed = rate_allow(&budget.auth)
		if !allowed {
			retry_after = rate_retry_after(&budget.auth)
		}
	case .Register:
		allowed = rate_allow(&budget.register)
		if !allowed {
			retry_after = rate_retry_after(&budget.register)
		}
	}

	if found {
		g_guard.ips[ip] = budget
	} else {
		g_guard.ips[strings.clone(ip)] = budget
	}
	return allowed, retry_after
}

// Seconds until `name` may be tried again, or 0 if it may be tried now.
auth_guard_locked_for :: proc(name: string) -> int {
	canon := auth_canonical(name, context.temp_allocator)

	sync.mutex_lock(&g_guard.lock)
	defer sync.mutex_unlock(&g_guard.lock)

	entry, found := g_guard.accounts[canon]
	if !found {
		return 0
	}
	remaining := entry.locked_until - unix_now()
	return remaining > 0 ? int(remaining) : 0
}

// Records the outcome of a credential check against `name`.
auth_guard_record :: proc(name: string, success: bool) {
	canon := auth_canonical(name, context.temp_allocator)
	now := unix_now()

	sync.mutex_lock(&g_guard.lock)
	defer sync.mutex_unlock(&g_guard.lock)

	if success {
		if key, _, found := delete_key_value(&g_guard.accounts, canon); found {
			delete(key)
		}
		return
	}

	entry, found := g_guard.accounts[canon]
	if !found {
		if len(g_guard.accounts) >= AUTH_GUARD_MAX_ENTRIES {
			prune_accounts_locked(now)
		}
		if len(g_guard.accounts) >= AUTH_GUARD_MAX_ENTRIES {
			return // the per-address budget still applies
		}
	}

	entry.failures += 1
	entry.last = now
	if entry.failures >= AUTH_LOCK_THRESHOLD {
		entry.locked_until = now + i64(auth_lock_seconds(entry.failures))
	}

	if found {
		g_guard.accounts[canon] = entry
	} else {
		g_guard.accounts[strings.clone(canon)] = entry
	}
}

// The lock length after `failures` consecutive failures.
auth_lock_seconds :: proc(failures: int) -> int {
	if failures < AUTH_LOCK_THRESHOLD {
		return 0
	}
	seconds := AUTH_LOCK_BASE_SECONDS
	for _ in AUTH_LOCK_THRESHOLD ..< failures {
		seconds *= 2
		if seconds >= AUTH_LOCK_MAX_SECONDS {
			return AUTH_LOCK_MAX_SECONDS
		}
	}
	return seconds
}

@(private = "file")
delete_key_value :: proc(m: ^map[string]Account_Failures, key: string) -> (k: string, v: Account_Failures, found: bool) {
	if key not_in m^ {
		return "", {}, false
	}
	k, v = delete_key(m, key)
	return k, v, true
}

@(private = "file")
prune_accounts_locked :: proc(now: i64) {
	stale := make([dynamic]string, context.temp_allocator)
	for key, entry in g_guard.accounts {
		if now - entry.last > AUTH_GUARD_IDLE_SECONDS && entry.locked_until <= now {
			append(&stale, key)
		}
	}
	for key in stale {
		k, _ := delete_key(&g_guard.accounts, key)
		delete(k)
	}
}

@(private = "file")
prune_ips_locked :: proc(now: i64) {
	stale := make([dynamic]string, context.temp_allocator)
	for key, budget in g_guard.ips {
		if now - budget.last > AUTH_GUARD_IDLE_SECONDS {
			append(&stale, key)
		}
	}
	for key in stale {
		k, _ := delete_key(&g_guard.ips, key)
		delete(k)
	}
}
