"""Full-screen apps: snake, mines, typer, top; leaderboards and achievements."""
import json
import os
import re
import time

from wsclient import WS, strip_ansi

PORT = int(os.environ.get("PORT", "47999"))
fails = []


def check(name, cond, detail=""):
    print(f"{'PASS' if cond else 'FAIL'}  {name}" + (f"  [{detail}]" if detail and not cond else ""))
    if not cond:
        fails.append(name)


def session(cols=80, rows=24, ip=None):
    headers = f"X-Real-IP: {ip}\r\n" if ip else ""
    w = WS(port=PORT, extra_headers=headers)
    w.drain(0.6)
    w.send(json.dumps({"t": "size", "cols": cols, "rows": rows}), opcode=0x2)
    w.drain(0.3)
    return w


def app_names(controls):
    names = []
    for c in controls:
        try:
            m = json.loads(c)
        except ValueError:
            continue
        if m.get("t") == "app":
            names.append(m.get("name"))
    return names


def typer_passage(screen):
    lines = screen.replace("\r", "").split("\n")
    start = next((i for i, ln in enumerate(lines) if "TYPER" in ln), 0) + 2
    passage = ""
    for ln in lines[start:]:
        if not ln.startswith("  ") or "start typing" in ln:
            break
        passage += ln[2:]
    return passage.rstrip()


a = session(ip="10.9.0.1")
b = session(ip="10.9.0.2")

# --- snake -------------------------------------------------------------------
t, ctl = a.cmd("snake", 0.6)
screen = strip_ansi(t)
check("snake takes the alternate screen", "\x1b[?1049h" in t, repr(t[:80]))
check("snake draws its board", "SNAKE" in screen and "score 0" in screen, screen[:200])
check("snake tells the client a game is open", "snake" in app_names(ctl), str(ctl))

# It moves on its own: two frames a moment apart differ.
t1, _ = a.drain(0.35)
t2, _ = a.drain(0.35)
check("snake ticks without input", len(t1) > 0 and len(t2) > 0 and t1 != t2)

# Broadcasts are held back instead of being drawn over the game.
b.cmd("wall hello from b", 0.4)
t, _ = a.drain(0.4)
check("a wall does not land on the game", "hello from b" not in strip_ansi(t), strip_ansi(t)[-200:])
check("the game shows a notice is waiting", "✉ 1" in strip_ansi(t), strip_ansi(t)[:200])

a.send("p")
t, _ = a.drain(0.4)
check("p pauses", "paused" in strip_ansi(t), strip_ansi(t)[-200:])
paused1, _ = a.drain(0.4)
check("paused snake stops ticking", paused1 == "", repr(paused1[:80]))

a.send("q")
t, ctl = a.drain(0.6)
screen = strip_ansi(t)
check("q leaves the alternate screen", "\x1b[?1049l" in t, repr(t[-120:]))
check("the client is told the game closed", "" in app_names(ctl), str(ctl))
check("held notices are printed on exit", "hello from b" in screen, screen[-300:])
check("the prompt comes back", "webos:" in screen, screen[-200:])

# A run into the wall ends the game.
a.cmd("snake", 0.4)
t, _ = a.drain(4.5)
check("hitting the wall is game over", "game over" in strip_ansi(t), strip_ansi(t)[-300:])
a.send("q")
a.drain(0.5)

# Not from a pipe, a script or the background.
t, _ = a.cmd("snake | cat", 0.5)
check("snake refuses a pipe", "needs the terminal" in strip_ansi(t), strip_ansi(t))
t, _ = a.cmd("cat /nope | sort", 0.5)
check("a failing first stage still says why", "no such file" in strip_ansi(t), strip_ansi(t))
t, _ = a.cmd("snake &", 0.5)
check("snake refuses the background", "snake" in strip_ansi(t) and "\x1b[?1049h" not in t, strip_ansi(t))
t, _ = a.cmd("snake; echo ok", 0.5)
check("snake refuses a command list", "only be started from the prompt" in strip_ansi(t) and "\x1b[?1049h" not in t)
a.cmd("echo snake > /tmp/game.sh", 0.4)
t, _ = a.cmd("sh /tmp/game.sh", 0.5)
check("snake refuses a script", "only be started from the prompt" in strip_ansi(t), strip_ansi(t))

# Too small a terminal is refused rather than drawn garbled.
tiny = session(cols=20, rows=8, ip="10.9.0.3")
t, _ = tiny.cmd("snake", 0.5)
check("snake refuses a tiny terminal", "too small" in strip_ansi(t), strip_ansi(t))
tiny.close()

# The completion of a background job must also wait for the full-screen app.
a.cmd("echo 'sleep 1' > /tmp/notice.sh", 0.3)
a.cmd("echo 'echo background-ready' >> /tmp/notice.sh", 0.3)
a.cmd("sh /tmp/notice.sh &", 0.2)
a.cmd("mines -s", 0.3)
t, _ = a.drain(1.3)
check("background output stays off the game screen", "background-ready" not in strip_ansi(t) and "] done:" not in strip_ansi(t))
a.send("q")
t, _ = a.drain(0.5)
check("background output is shown on exit", "background-ready" in strip_ansi(t) and "] done:" in strip_ansi(t))

# --- mines -------------------------------------------------------------------
t, ctl = a.cmd("mines", 0.6)
screen = strip_ansi(t)
check("mines draws a 16x16 board", "MINES" in screen and "16x16" in screen, screen[:200])
a.send("f ")
t, _ = a.drain(0.5)
check("opening a flagged first cell does not start the game", "flags 1" in strip_ansi(t))
t, _ = a.drain(1.2)
check("a flagged first cell leaves the clock stopped", t == "")
a.send("f")
a.drain(0.3)
a.send(" ")
t, _ = a.drain(0.5)
screen = strip_ansi(t)
check("the first cell is never a mine", "boom" not in screen, screen[-200:])
check("the first open clears an area", re.search(r"[1-8]", screen.split("\n", 2)[-1]) is not None, screen[:400])
a.send("f")
t, _ = a.drain(0.4)
a.send("\x1b[A")  # arrow up, as a terminal sends it
t, _ = a.drain(0.4)
check("arrow keys redraw the board", "MINES" in strip_ansi(t))
a.send("\x1b")  # a lone escape quits
t, ctl = a.drain(0.6)
check("escape quits mines", "\x1b[?1049l" in t and "webos:" in strip_ansi(t), strip_ansi(t)[-200:])

small = session(cols=40, rows=18, ip="10.9.0.4")
t, _ = small.cmd("mines", 0.6)
check("a small terminal gets the 9x9 board", "9x9" in strip_ansi(t), strip_ansi(t)[:200])
small.send("q")
small.drain(0.4)
small.close()

# --- typer -------------------------------------------------------------------
t, _ = a.cmd("typer", 0.6)
screen = strip_ansi(t)
check("typer shows a passage", "TYPER" in screen and "start typing" in screen, screen[:300])

# Recover the passage from the screen: the lines between the status line and
# the hint, each indented by two spaces, wrapped after a space.
passage = typer_passage(screen)
check("passage recovered", len(passage) > 40, repr(passage))

# A mistake is shown, and backspace fixes it.
a.send("#")
t, _ = a.drain(0.3)
a.send("\x7f")
a.drain(0.3)

# Pasting the whole passage at once is not a human typing.
a.send(passage)
t, _ = a.drain(0.6)
screen = strip_ansi(t)
check("typer reports wpm and accuracy", "wpm" in screen and "accuracy" in screen, screen[-300:])
check("a paste is not recorded", "not recorded" in screen, screen[-300:])
a.send("q")  # once finished, q quits (while typing it is just a letter)
t, _ = a.drain(0.5)
check("q quits a finished typer", "webos:" in strip_ansi(t), strip_ansi(t)[-200:])

t, _ = a.cmd("cat /var/games/typer.scores", 0.4)
check("no pasted score on the board", "no such file" in strip_ansi(t) or strip_ansi(t).count("\t") == 0, strip_ansi(t))

t, _ = a.cmd("typer", 0.5)
passage = typer_passage(strip_ansi(t))
for offset in range(0, len(passage), 5):
    a.send(passage[offset:offset + 5])
    t, _ = a.drain(0.4)
check("a completed passage at a qualifying speed is ranked", "#1 on the leaderboard" in strip_ansi(t))
a.send("q")
a.drain(0.5)
t, _ = a.cmd("cat /var/games/typer.scores", 0.5)
check("the qualifying score is stored", re.search(r"\d+\tguest\d+\t\d+", strip_ansi(t)) is not None, strip_ansi(t))

# --- top ---------------------------------------------------------------------
a.cmd("snake", 0.4)
a.send("p")  # keep it on screen, paused
a.drain(0.3)
t, ctl = b.cmd("top", 1.3)
screen = strip_ansi(t)
check("top shows storage", "storage" in screen, screen[:300])
check("top lists sessions and processes", "SESSION" in screen and "PID" in screen, screen[:600])
check("top shows who is in a game", "snake" in screen, screen[:900])
check("top refreshes by itself", t.count("\x1b[H") >= 2, str(t.count("\x1b[H")))
b.send("q")
t, _ = b.drain(0.5)
check("q quits top", "webos:" in strip_ansi(t), strip_ansi(t)[-200:])
a.send("q")
a.drain(0.5)

# --- leaderboards ------------------------------------------------------------
t, _ = a.cmd("scores", 0.5)
screen = strip_ansi(t)
check("scores lists every board", all(g in screen for g in ("snake", "typer", "mines 16x16", "mines 9x9")), screen)
t, _ = a.cmd("scores tetris", 0.4)
check("an unknown board is an error", "no game called" in strip_ansi(t), strip_ansi(t))
t, _ = a.cmd("ls /var", 0.4)
check("/var holds the system directories", "games" in strip_ansi(t) and "achievements" in strip_ansi(t), strip_ansi(t))
t, _ = a.cmd("echo forged > /var/games/snake.scores", 0.4)
check("guests cannot forge a leaderboard", "permission denied" in strip_ansi(t).lower(), strip_ansi(t))

# --- achievements ------------------------------------------------------------
# Use a fresh guest so a random snake score cannot earn the first achievement.
a.close()
a = session(ip="10.9.0.6")
t, _ = a.cmd("echo a b c | tr upper | rev", 0.6)
screen = strip_ansi(t)
check("a three-stage pipeline unlocks Plumber", "achievement unlocked" in screen and "Plumber" in screen, screen)
check("a guest is told how to keep it", "register" in screen, screen)
t, _ = a.cmd("echo x | cat | cat", 0.6)
check("an achievement is announced once", "achievement unlocked" not in strip_ansi(t), strip_ansi(t))

t, _ = a.cmd("achievements", 0.5)
screen = strip_ansi(t)
check("achievements lists earned ones", "★ Plumber" in screen, screen)
check("and the ones still to get", "☆" in screen, screen)

# Registering keeps what the guest earned.
a.send("register gamer1 hunter2pass\r")
t, _ = a.drain(1.5)
screen = strip_ansi(t)
check("registering unlocks Card carrier", "Card carrier" in screen, screen)
t, _ = a.cmd("cat /var/achievements/gamer1", 0.5)
screen = strip_ansi(t)
check("the account's file holds both", "piper" in screen and "registered" in screen, screen)

# Another session logging in to the same account sees them.
c = session(ip="10.9.0.5")
c.send("login gamer1 hunter2pass\r")
c.drain(1.5)
t, _ = c.cmd("achievements", 0.5)
screen = strip_ansi(t)
check("achievements follow the account", "★ Plumber" in screen and "★ Card carrier" in screen, screen)
t, _ = c.cmd("echo a | cat | cat", 0.6)
check("already earned on the account: no repeat", "achievement unlocked" not in strip_ansi(t), strip_ansi(t))
t, _ = b.cmd("achievements gamer1", 0.5)
check("anyone can look at an account's achievements", "★ Plumber" in strip_ansi(t), strip_ansi(t))
t, _ = b.cmd("achievements nosuchperson", 0.5)
check("an unknown account is an error", "no account named" in strip_ansi(t), strip_ansi(t))

# Logging out leaves a fresh guest.
c.cmd("logout", 0.5)
t, _ = c.cmd("achievements", 0.5)
check("logout drops the account's achievements", "★" not in strip_ansi(t).split("\n", 2)[-1], strip_ansi(t))

# Others: theme, Explorer.
t, _ = b.cmd("theme ocean", 0.5)
check("theme unlocks Stylist", "Stylist" in strip_ansi(t), strip_ansi(t))
seen = ""
for d in ["/", "/tmp", "/pub", "/etc", "/home", "/var", "/var/games", "/var/log", "/var/achievements", "/tmp"]:
    t, _ = b.cmd(f"cd {d}", 0.25)
    seen += strip_ansi(t)
check("revisiting does not count twice", "Explorer" not in seen, seen[-300:])
t, _ = b.cmd("cd /home/gamer1", 0.5)
check("ten different directories unlock Explorer", "Explorer" in strip_ansi(t), strip_ansi(t))

for w in (a, b, c):
    w.close()

if fails:
    print(f"\n{len(fails)} failed")
    raise SystemExit(1)
print("\nall passed")
