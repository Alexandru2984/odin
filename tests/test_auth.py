"""Authentication throttling that a reconnect cannot reset.

The per-connection bucket alone let an attacker reconnect for a fresh burst
of guesses; these checks hold the process-wide memories to account: a name
locks after repeated failures whichever connection they came from, a lock is
the same for a name that does not exist, a correct password does not slip
past a lock, and new accounts are budgeted per address.
"""
import os
import sys

from wsclient import WS, strip_ansi

PORT = int(os.environ.get("PORT", "47999"))
fails = []


def check(name, cond, detail=""):
    print(f"{'PASS' if cond else 'FAIL'}  {name}" + (f"  [{detail}]" if detail and not cond else ""))
    if not cond:
        fails.append(name)


def session(ip):
    # From loopback the server honours X-Real-IP, which lets one test stand in
    # for several addresses.
    s = WS(port=PORT, extra_headers=f"X-Real-IP: {ip}\r\n")
    s.drain(0.4)
    return s


owner = session("10.0.0.1")
t, _ = owner.cmd("register carol carolpass123", 2.0)
check("account created", "welcome, carol" in strip_ansi(t), strip_ansi(t)[:200])
owner.cmd("logout", 0.4)

# Five failures, each from a brand-new connection and a different address, so
# neither the connection bucket nor the address budget is what stops them.
for i in range(5):
    s = session(f"10.0.1.{i + 1}")
    t, _ = s.cmd("login carol wrong-guess-%d" % i, 2.0)
    check(f"guess {i + 1} is rejected normally", "incorrect username or password" in strip_ansi(t),
          strip_ansi(t)[:200])
    s.close()

s = session("10.0.1.99")
t, _ = s.cmd("login carol wrong-again", 1.0)
out = strip_ansi(t)
check("the name is locked after repeated failures", "too many failed attempts" in out, out[:200])

t, _ = s.cmd("login carol carolpass123", 1.0)
out = strip_ansi(t)
check("even the right password waits out the lock", "logged in" not in out and "too many failed" in out,
      out[:200])
s.close()

# A name that does not exist locks the same way: the message is not an oracle.
for i in range(5):
    s = session(f"10.0.2.{i + 1}")
    s.cmd("login nobody-here guess%d-xx" % i, 2.0)
    s.close()
s = session("10.0.2.99")
t, _ = s.cmd("login nobody-here another-guess", 1.0)
check("unknown names lock identically", "too many failed attempts" in strip_ansi(t), strip_ansi(t)[:200])
s.close()

# Other accounts are unaffected.
s = session("10.0.3.1")
t, _ = s.cmd("register dave davepass1234", 2.0)
t, _ = s.cmd("logout", 0.4)
t, _ = s.cmd("login dave davepass1234", 2.0)
check("an unrelated account still logs in", "logged in as dave" in strip_ansi(t), strip_ansi(t)[:200])
s.close()

# One address may create a few accounts, then has to wait — however many
# connections it spreads them across.
made = 0
refused = False
for i in range(5):
    s = session("10.0.4.1")
    t, _ = s.cmd(f"register spam{i} spampass1234", 2.0)
    out = strip_ansi(t)
    if "welcome" in out:
        made += 1
    if "too many new accounts" in out:
        refused = True
    s.close()
check("an address can register a few accounts", made == 3, f"made {made}")
check("then further sign-ups from it are refused", refused)

s = session("10.0.4.2")
t, _ = s.cmd("register fresh01 freshpass123", 2.0)
check("a different address can still sign up", "welcome" in strip_ansi(t), strip_ansi(t)[:200])
s.close()

# --- nicknames cannot be used to intercept messages ---------------------------
squat = session("10.0.5.1")
t, _ = squat.cmd("name erin", 0.6)
check("a guest may take a free nickname", "you are now" in strip_ansi(t), strip_ansi(t)[:200])

other = session("10.0.5.2")
t, _ = other.cmd("name erin", 0.6)
check("a nickname in use online is refused", "already called that" in strip_ansi(t), strip_ansi(t)[:200])
t, _ = other.cmd("name guest1", 0.6)
check("guestN names are reserved", "reserved" in strip_ansi(t), strip_ansi(t)[:200])

real = session("10.0.5.3")
real.cmd("register erin erinpass1234", 2.0)
seen, _ = squat.drain(0.6)
check("registering takes the nickname back from the guest",
      "belongs to a registered account" in strip_ansi(seen), strip_ansi(seen)[:200])
other.cmd("msg erin hello-erin", 0.6)
got_squat, _ = squat.drain(0.6)
got_real, _ = real.drain(0.6)
check("a message for the account reaches the account", "hello-erin" in strip_ansi(got_real),
      strip_ansi(got_real)[:200])
check("and not the former squatter", "hello-erin" not in strip_ansi(got_squat),
      strip_ansi(got_squat)[:200])
for x in (squat, other, real):
    x.close()

print()
if fails:
    print(f"{len(fails)} FAILED: {', '.join(fails)}")
    sys.exit(1)
print("all auth throttling checks passed")
