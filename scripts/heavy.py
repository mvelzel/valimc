#!/usr/bin/env python3
"""Run a heavy command in a machine-wide slot, at low priority.

    python3 scripts/heavy.py mix test
    python3 scripts/heavy.py python3 scripts/check_vanilla.py
    python3 scripts/heavy.py --measure python3 bench/swarm.py run together
    python3 scripts/heavy.py --status

`--measure` keeps the normal priority and waits for a quiet host first, as what else
runs would be measured too. Meanwhile `.local/heavy/quiet` is there, for others to
hold their builds: `while [ -e .../.local/heavy/quiet ]; do sleep 10; done; mix test`.

Heavy means the full test suite, all vanilla stages, a release build or a
benchmark: anything that keeps most cores busy for minutes. Every checkout and
worktree shares the slots in the main checkout's `.local/heavy/`, so sessions
queue instead of overloading the host. `VALIMC_HEAVY_SLOTS` sets how many
(default 1). A slot is an flock on its file and frees itself when its holder
exits. Waiters get it in the order they came. Commands started under a slot (`VALIMC_HEAVY_HELD`) take no second one.
"""
import atexit, json, os, pathlib, signal, subprocess, sys, time
import fcntl

import bounded

root = pathlib.Path(__file__).resolve().parent.parent
NICENESS = 10


def main_checkout():
    """The checkout holding this one's Git directory: itself, or a worktree's main checkout."""
    common = subprocess.run(['git', '-C', str(root), 'rev-parse', '--git-common-dir'],
                            capture_output=True, text=True, check=True).stdout.strip()
    return (root / common).resolve().parent


def slot_paths():
    directory = main_checkout() / '.local/heavy'
    directory.mkdir(parents=True, exist_ok=True)
    count = max(1, int(os.environ.get('VALIMC_HEAVY_SLOTS', '1')))
    return [directory / f'slot-{index}.lock' for index in range(count)]


def describe(path):
    try:
        holder = json.loads(path.read_text())
    except (OSError, ValueError):
        return 'unknown holder'
    minutes = (time.time() - holder['started']) / 60
    return f"pid {holder['pid']}, {minutes:.0f} min, {holder['cwd']}: {holder['command']}"


def try_slot(path):
    handle = path.open('a+')
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        handle.close()
        return None
    return handle


def queue_up():
    """This process's place in the queue: a file named by its time, locked while it waits."""
    directory = main_checkout() / '.local/heavy/queue'
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f'{time.time_ns():020d}-{os.getpid()}'
    return path, try_slot(path)


def first(place, slots):
    """Whether nobody who still waits came before, but for as many as there are slots."""
    before = 0
    for path in sorted(place.parent.iterdir()):
        if path == place:
            break
        handle = try_slot(path)
        if handle:
            # Its process is gone.
            path.unlink(missing_ok=True)
            handle.close()
        else:
            before += 1
    return before < slots


def acquire(command):
    """Blocks until a slot is free; returns its open, locked file."""
    paths, waited = slot_paths(), False
    place, ticket = queue_up()
    while True:
        for path in paths if first(place, len(paths)) else []:
            handle = try_slot(path)
            if handle:
                place.unlink(missing_ok=True)
                ticket.close()
                handle.seek(0)
                handle.truncate()
                handle.write(json.dumps({'pid': os.getpid(), 'started': time.time(),
                                         'cwd': os.getcwd(), 'command': ' '.join(command)}))
                handle.flush()
                if waited:
                    print('heavy: got a slot', file=sys.stderr, flush=True)
                return handle
        if not waited:
            print(f'heavy: all {len(paths)} slots are busy; waiting', file=sys.stderr)
            for path in paths:
                print(f'  {describe(path)}', file=sys.stderr)
            sys.stderr.flush()
            waited = True
        time.sleep(2)


def status():
    for index, path in enumerate(slot_paths()):
        handle = try_slot(path)
        if handle:
            handle.close()
            print(f'slot {index}: free')
        else:
            print(f'slot {index}: {describe(path)}')


def quiet():
    """Waits until the host has been mostly idle for half a minute, for at most half an hour."""
    calm = 0
    for _ in range(360):
        idle = subprocess.run(['ps', '-Ao', 'pcpu='], capture_output=True, text=True).stdout
        calm = calm + 1 if sum(map(float, idle.split())) < 200 else 0
        if calm == 6:
            return
        time.sleep(5)
    sys.exit('heavy: the host never got quiet')


def run(command, measure=False):
    if os.environ.get('VALIMC_HEAVY_HELD'):
        os.execvp(command[0], command)
    slot = acquire(command)
    still = main_checkout() / '.local/heavy/quiet'
    if measure:
        still.touch()
        atexit.register(still.unlink, missing_ok=True)
        quiet()
    # The only one of its kind on the host may take twice as much as others.
    watch = bounded.Watch(2 * bounded.limit())
    process = subprocess.Popen(command, env=dict(os.environ, VALIMC_HEAVY_HELD='1'),
                               preexec_fn=lambda: os.nice(0 if measure else NICENESS))
    # A terminal's Ctrl-C reaches the command's process group directly; a TERM or
    # HUP sent to this wrapper alone is passed on.
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda sig, _frame: process.send_signal(sig))
    code = process.wait()
    print(f'heavy: {watch.end()}', file=sys.stderr)
    slot.close()
    return 128 - code if code < 0 else code


if __name__ == '__main__':
    arguments = sys.argv[1:]
    if arguments == ['--status']:
        status()
    elif arguments[:1] == ['--measure'] and len(arguments) > 1:
        sys.exit(run(arguments[1:], measure=True))
    elif not arguments or arguments[0].startswith('-'):
        sys.exit(__doc__)
    else:
        sys.exit(run(arguments))
