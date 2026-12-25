"""Interactive lessons, private account progress and public guestbook entries."""
import os

from wsclient import WS, strip_ansi

PORT = int(os.environ.get("PORT", "47999"))
fails = []


def check(name, cond, detail=""):
    print(f"{'PASS' if cond else 'FAIL'}  {name}" + (f"  [{detail}]" if detail and not cond else ""))
    if not cond:
        fails.append(name)


def session(index):
    client = WS(port=PORT, extra_headers=f"X-Real-IP: 10.12.0.{index}\r\n")
    greeting, _ = client.drain(0.5)
    check("the welcome message advertises the tutorial", "guided shell tutorial" in strip_ansi(greeting))
    return client


def run(client, line, wait=0.4):
    return strip_ansi(client.cmd(line, wait)[0])


a = session(1)
b = session(2)
c = session(3)

# A lesson must be performed successfully at the prompt. Pausing and listing
# lessons cannot accidentally award progress.
out = run(a, "learn")
check("the tutorial starts at the first lesson", "0/12 lessons completed" in out and "Where am I?" in out, out)
out = run(a, "echo pwd")
check("printing the exercise is not completing it", "completed (" not in out, out)
out = run(a, "pwd")
check("the first exercise advances automatically", "completed (1/12)" in out and "cd /etc" in out, out)
run(a, "learn stop")
run(a, "cd /etc")
check("paused commands do not change progress", "1/12 lessons completed" in run(a, "learn list"))
run(a, "learn next")
out = run(a, "cd /definitely-missing")
check("a failed command does not complete the lesson", "completed (" not in out, out)
out = run(a, "cd    /etc")
check("the lexer accepts equivalent spacing", "completed (2/12)" in out, out)

# Pre-registration progress follows the account. Two sessions may complete
# different lessons concurrently without overwriting each other's results.
check("registration succeeds", "welcome, learner" in run(a, "register learner fixture-pass-1", 1.5))
check("guest progress transfers to the account", "2/12 lessons completed" in run(a, "learn list"))
check("another session can log in", "logged in as learner" in run(b, "login learner fixture-pass-1", 1.5))
check("the second session sees saved progress", "2/12 lessons completed" in run(b, "learn list"))
run(a, "learn listing")
run(b, "learn reading")
a.send("ls /etc\r")
b.send("cat /etc/motd\r")
a.drain(0.5)
b.drain(0.5)
check("concurrent progress is merged", "4/12 lessons completed" in run(a, "learn list"))
check("both sessions see the merged progress", "4/12 lessons completed" in run(b, "learn list"))

check("a separate guest has independent progress", "0/12 lessons completed" in run(c, "learn list"))
check("even the owner cannot read private progress files", "no such file" in run(a, "cat /var/learn/learner"))
check("another visitor cannot read private progress", "no such file" in run(c, "cat /var/learn/learner"))
out = run(c, "echo directory > /var/learn/learner")
check("tutorial progress cannot be forged through redirection", "permission denied" in out or "no such file" in out, out)

# Complete every remaining exercise through the real shell. The commands
# intentionally use safe reads and a short background job.
run(a, "learn next")
exercises = (
    'echo "hello  world"',
    "echo WebOS | grep WebOS",
    "echo webos | tr upper | rev",
    "cat < /etc/motd",
    "echo $PWD",
    "echo $(pwd)",
    "test -f /etc/motd && echo found",
    "sleep 1 &",
)
for count, exercise in enumerate(exercises, start=5):
    out = run(a, exercise)
    check(f"lesson {count} completes with its actual shell command", f"completed ({count}/12)" in out, out)
check("a completed tutorial unlocks Graduate", "★ Graduate" in run(a, "achievements"))
out = run(b, "learn list")
check("the other session sees completion", "12/12 lessons completed" in out, out)
check("the account does not unlock Graduate twice", "achievement unlocked" not in out, out)
run(b, "logout")
check("logout clears the account progress from the session", "0/12 lessons completed" in run(b, "learn list"))

# The guestbook is public to read, but each signature belongs to the
# authenticated account that wrote it. Updates, removals and bounds are real
# server operations rather than client conventions.
check("an unsigned book is empty", "0/100 signatures" in run(c, "guestbook"))
check("guests cannot sign", "sign in" in run(c, "guestbook sign forged"))
check("an account can sign", "Signature saved" in run(a, "guestbook sign Hello from learner"))
check("signing unlocks Signed", "★ Signed" in run(a, "achievements"))
out = run(b, "guestbook")
check("a guest can read the public signature", "learner" in out and "Hello from learner" in out, out)
check("a second account is created", "welcome, visitor" in run(c, "register visitor fixture-pass-2", 1.5))
check("the second account can sign", "Signature saved" in run(c, "guestbook sign Hello from visitor"))
check("updating replaces the account's entry", "Signature saved" in run(a, "guestbook sign Updated by learner"))
out = run(b, "guestbook")
check("only the changed signature is replaced", "2/100 signatures" in out and "Updated by learner" in out and "Hello from visitor" in out and "Hello from learner" not in out, out)
check("oversized signatures are rejected", "1 to 120 characters" in run(a, "guestbook sign " + "x" * 121))
check("invalid pages are rejected", "page must be between" in run(b, "guestbook 99"))
check("a guest cannot remove signatures", "sign in" in run(b, "guestbook remove"))
check("one account cannot name another account for deletion", "usage: guestbook remove" in run(c, "guestbook remove learner"))
check("one account can delete its own signature", "Signature removed" in run(c, "guestbook remove"))
out = run(b, "guestbook")
check("removing one entry preserves the other", "1/100 signatures" in out and "Updated by learner" in out and "Hello from visitor" not in out, out)
out = run(b, "echo forged > /var/guestbook.tsv")
check("the backing file is read-only to guests", "permission denied" in out, out)
out = run(c, "echo forged > /var/guestbook.tsv")
check("the backing file is read-only to accounts", "permission denied" in out, out)
check("the guestbook remains unchanged", "Updated by learner" in run(b, "guestbook"))

for client in (a, b, c):
    client.close()

if fails:
    print(f"\n{len(fails)} FAILED: {', '.join(fails)}")
    raise SystemExit(1)
print("\nall passed")
