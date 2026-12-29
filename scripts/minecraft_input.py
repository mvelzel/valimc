#!/usr/bin/env python3
"""Play the running dedicated test client: send input, get back pictures and chat.

  minecraft_input.py session           plays each line it reads; ` | ` between commands
  minecraft_input.py CMD [CMD...]      plays them once (`-` reads them from stdin)

It answers once the game took all commands: the new chat lines, and the path of one
picture sheet with every `shot`, numbered. Commands:

  say TEXT               send TEXT in the chat (`say /tick rate 5`)
  aim SELECTOR | X Y Z   look at an entity's eyes or a point: `aim @n[type=boat]`
  hold KEY MS            hold a key: `hold w 1500`
  use [MS] | attack [MS] right or left mouse button, held for MS
  shot [COUNT [EVERY]]   a picture now, or COUNT of them EVERY ms (default 500)
  until TEXT [MS]        wait for a chat line with TEXT (at most 10 s, or MS)
  wait MS
  key NAME | keydown NAME | keyup NAME     type TEXT        look DX DY [STEPS]
  click X Y [left|right|middle] [COUNT]    move X Y         drag X1 Y1 X2 Y2 [BUTTON] [STEPS]
  press|down|up [BUTTON]                   scroll Y (positive = wheel up)
  release (all held buttons/keys)          state       field open|closed (waits for it)

Pictures can be taken while keys are down: `keydown w | shot 4 400 | keyup w`.
`--keep NAME` before the commands also saves the sheet as NAME.jpg in the run's
directory, for a report.

Key names follow SDL (e, t, Escape, Return, F3, Left Shift, Space, 1) plus aliases
shift, ctrl, alt, cmd, esc and enter. `look` works while the game holds the mouse;
`click`, `move` and `drag` while a screen shows the pointer: X and Y are points of a
single picture (1280x720), as you see them in it. Shift-click: `keydown shift | click X Y |
keyup shift`.
"""
import pathlib
import re
import shutil
import socket
import subprocess
import sys
import termios
import time

from minecraft_client import ROOT, current, input_socket

# `--second` as the first argument talks to the second client of a scene for two.
SECOND = sys.argv[1:2] == ["--second"]
if SECOND:
    del sys.argv[1]

# The bridge's own limits are 512 actions and 60 s a batch.
BATCH_ACTIONS = 300
BATCH_MS = 45_000
SIZE = 1280
# The game's window in points, below its title bar.
WINDOW = 854
TITLE = 32


def expand(command):
    """The bridge's commands of one of ours."""
    if command.lstrip().startswith("type "):
        # A space at the end counts: the game completes the next word after it.
        return [command.lstrip()]
    name, _, rest = command.strip().partition(" ")
    if name == "say":
        # The game opens the chat at its next tick, whatever the tick rate; text waits for it.
        return ["key t", f"type {rest}", "key Return", "field closed", "wait 100"]
    if name == "aim":
        at = f"entity {rest} eyes" if rest.startswith("@") else rest
        # Without the anchor a command looks from the feet.
        return expand(f"say /execute anchored eyes run rotate @s facing {at}")
    if name == "hold":
        key, _, held = rest.rpartition(" ")
        return [f"keydown {key}", f"wait {int(held)}", f"keyup {key}"]
    if name in ("use", "attack"):
        button = "right" if name == "use" else "left"
        return [f"down {button}", f"wait {int(rest or 120)}", f"up {button}", "wait 60"]
    if name == "shot":
        numbers = [int(n) for n in rest.split()] + [None, None]
        count, every = numbers[0] or 1, numbers[1] or 500
        return ["key F2", f"wait {every}"] * (count - 1) + ["key F2", "wait 60"]
    if name in ("click", "move", "drag"):
        words = rest.split()
        for i in range(4 if name == "drag" else 2):
            words[i] = str(round(float(words[i]) * WINDOW / SIZE) + TITLE * (i % 2))
        if name == "click" and len(words) > 3:
            # The bridge clicks at most three times at once.
            times = int(words[3])
            return [" ".join([name, *words[:3], str(min(3, times - n))]) for n in range(0, times, 3)]
        if name == "drag" and len(words) < 6:
            # The game looks at the pointer once a frame: a slower drag misses no slot.
            way = max(abs(int(words[2]) - int(words[0])), abs(int(words[3]) - int(words[1])))
            words = [*(words + ["left"])[:5], str(min(120, max(8, way // 4)))]
        return [" ".join([name, *words])]
    return [command.strip()]


def batches(commands):
    """Bridge commands in batches within its limits, an `until` in one of its own."""
    batch, actions, duration = [], 0, 0
    for command in commands:
        name, _, rest = command.partition(" ")
        cost = 6 + (len(rest) if name == "type" else 120 if name in ("look", "drag") else 0)
        pause = int(rest) if name == "wait" else 0
        full = actions + cost > BATCH_ACTIONS or duration + pause > BATCH_MS
        if batch and (full or name == "until"):
            yield batch
            batch, actions, duration = [], 0, 0
        batch.append(command)
        actions, duration = actions + cost, duration + pause
        if name == "until":
            yield batch
            batch, actions, duration = [], 0, 0
    if batch:
        yield batch


def send(batch):
    path = input_socket(ROOT, SECOND)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(90)
        try:
            client.connect(str(path))
        except OSError as error:
            raise SystemExit(f"No test client input bridge at {path}: {error}. "
                             "Launch scripts/minecraft_client.py first.")
        client.sendall("\n".join(batch).encode() + b"\n")
        client.shutdown(socket.SHUT_WR)
        reply = b""
        while chunk := client.recv(4096):
            reply += chunk
    return reply.decode(errors="replace").strip()


def entered(run):
    """Waits, once a run, until the client is in the world (or on its death screen)."""
    mark, log = run / "entered", run / "game/logs/latest.log"
    deadline, joined = time.monotonic() + 120, None
    while not mark.exists():
        if not joined and log.is_file() and "joined the game" in log.read_text(errors="replace"):
            joined = time.monotonic()
        if joined and ("relative=yes" in send(["state"]) or time.monotonic() > joined + 8):
            mark.touch()
        elif time.monotonic() > deadline:
            raise SystemExit("The client did not enter the world in two minutes")
        else:
            time.sleep(0.5)


def pictures(folder):
    return set(folder.glob("*.png")) if folder.is_dir() else set()


def finished(path):
    """Whether the game wrote the whole PNG."""
    with path.open("rb") as file:
        file.seek(max(path.stat().st_size - 8, 0))
        return file.read() == b"IEND\xaeB`\x82"


def sheet(run, wanted, before):
    """The pictures taken since `before` in one file, numbered from the first."""
    folder = run / "game/screenshots"
    deadline = time.monotonic() + 5
    while True:
        taken = sorted(pictures(folder) - before, key=lambda p: p.stat().st_mtime_ns)
        if len(taken) >= wanted and all(map(finished, taken)):
            break
        if time.monotonic() > deadline:
            taken = [p for p in taken if finished(p)]
            print(f"only {len(taken)} of {wanted} pictures were taken")
            break
        time.sleep(0.05)
    if not taken:
        return None
    views = run / "views"
    views.mkdir(exist_ok=True)
    target = views / f"{len(list(views.glob('*.jpg'))) + 1:03}.jpg"
    columns, width = (1, SIZE) if len(taken) == 1 else (2, 800) if len(taken) < 5 else (3, 640)
    tiles = [part for i, p in enumerate(taken, 1) for part in ("-label", str(i), str(p))]
    subprocess.run(["montage", *tiles, "-tile", f"{columns}x", "-geometry", f"{width}x+2+2",
                    "-quality", "85", str(target)], check=True)
    for path in taken:
        path.unlink()
    return target


class Chat:
    """The chat lines the client logged since the last call."""

    def __init__(self, run):
        self.log = run / "game/logs/latest.log" if run else None
        self.at = self.log.stat().st_size if self.log and self.log.is_file() else 0
        self.lines = []

    def read(self):
        if self.log and self.log.is_file():
            with self.log.open("rb") as file:
                file.seek(self.at)
                new = file.read()
            new = new[:new.rfind(b"\n") + 1]
            self.at += len(new)
            said = [line.split("[CHAT]", 1)[1].strip()
                    for line in new.decode(errors="replace").splitlines() if "[CHAT]" in line]
            self.lines += [line for line in said if not line.startswith("Saved screenshot as")]
        return self.lines

    def until(self, rest):
        """Waits for a chat line with a text, at most 10 s (or its own time)."""
        found = re.fullmatch(r"(.+?)(?: (\d+))?", rest)
        deadline = time.monotonic() + int(found[2] or 10_000) / 1000
        while time.monotonic() < deadline:
            if any(found[1] in line for line in self.read()):
                return "ok"
            time.sleep(0.05)
        return f"error no chat line with {found[1]!r}"


def play(commands, keep=None):
    """Plays `commands` and prints what came of them; whether the game took them all."""
    bridge = [line for command in commands for line in expand(command)]
    link = current(SECOND)
    run = link.resolve() if link.exists() else None
    if run:
        entered(run)
    chat = Chat(run)
    before = pictures(run / "game/screenshots") if run else set()
    taken = 0
    for batch in batches(bridge):
        reply = chat.until(batch[0][6:]) if batch[0].startswith("until ") else send(batch)
        if not reply.startswith("ok"):
            break
        taken += batch.count("key F2")
    print(reply)
    for line in chat.read():
        print("chat:", line)
    if run and taken:
        view = sheet(run, taken, before)
        if view:
            print("pictures:", view)
            if keep:
                shutil.copyfile(view, run / f"{keep}.jpg")
    return reply.startswith("ok")


def session():
    """A line of commands (` | ` between them) at a time, until the input ends."""
    if sys.stdin.isatty():
        # No echo, and lines longer than a terminal's 1024 bytes.
        mode = termios.tcgetattr(sys.stdin)
        mode[3] &= ~(termios.ECHO | termios.ICANON)
        termios.tcsetattr(sys.stdin, termios.TCSANOW, mode)
    print("ready", flush=True)
    for line in sys.stdin:
        words = line.strip("\n") if line.strip() else ""
        if not words:
            continue
        keep = re.match(r"--keep ([\w.-]+) \| ", words)
        if keep:
            words = words[keep.end():]
        try:
            play(words.split(" | "), keep and keep[1])
        except (OSError, ValueError, SystemExit, subprocess.CalledProcessError) as error:
            print("error", error)
        print("done", flush=True)
    return 0


def main():
    commands = sys.argv[1:]
    if commands == ["session"]:
        return session()
    keep = None
    if commands and commands[0] == "--keep":
        keep, commands = commands[1], commands[2:]
        if not re.fullmatch(r"[\w.-]+", keep):
            raise SystemExit("--keep takes a plain file name")
    if not commands or commands[0] in ("-h", "--help"):
        print(__doc__.strip())
        return 0 if commands else 2
    if commands == ["-"]:
        commands = [line for line in sys.stdin.read().splitlines() if line.strip()]
    if any("\n" in command for command in commands):
        raise SystemExit("One command per argument")
    return 0 if play(commands, keep) else 1


if __name__ == "__main__":
    sys.exit(main())
