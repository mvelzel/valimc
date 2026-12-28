#!/usr/bin/env python3
"""Run a command that may take only so much memory, all its processes together.

    python3 scripts/bounded.py mix test test/passage_test.exs
    VALIMC_MEMORY=12 python3 scripts/bounded.py COMMAND...

Past the limit, `VALIMC_MEMORY` gigabytes or a quarter of the host's, everything the
command started is killed. It is also killed, whatever it takes itself, once the system
says that memory is critical; whatever it starts after that is killed too. What is compressed or swapped out counts too, which `ps`
leaves out on a Mac. The most it took is said at the end, with the processor time.
`run_tests.py`, `heavy.py`, `check_vanilla.py` and `plugins/test/live.py` do the same for
what they start.
"""
import ctypes, os, pathlib, resource, signal, subprocess, sys, threading, time

GIGABYTE = 1 << 30
# Seconds between two looks: something that runs away takes a few gigabytes in each.
PACE = 0.25
MAC = sys.platform == 'darwin'
libproc = ctypes.CDLL('/usr/lib/libproc.dylib') if MAC else None
libc = ctypes.CDLL(None)


def host_memory():
    return os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_PHYS_PAGES')


def limit():
    """In gigabytes."""
    return float(os.environ.get('VALIMC_MEMORY', 0)) or host_memory() / 4 / GIGABYTE


def children(pid):
    if MAC:
        found = (ctypes.c_int * 4096)()
        count = libproc.proc_listchildpids(pid, found, ctypes.sizeof(found))
        return found[:max(count, 0)]
    try:
        return [int(p) for task in pathlib.Path(f'/proc/{pid}/task').iterdir() for p in (task / 'children').read_text().split()]
    except OSError:
        return []


def taken(pid):
    """What a process takes of the host's memory, in bytes; None when it is gone."""
    if MAC:
        # rusage_info_v0: a uuid of 16 bytes, then numbers of 8, the eighth of them ri_phys_footprint.
        info = (ctypes.c_uint64 * 64)()
        return info[9] if libproc.proc_pid_rusage(pid, 0, ctypes.byref(info)) == 0 else None
    try:
        lines = pathlib.Path(f'/proc/{pid}/status').read_text().splitlines()
    except OSError:
        return None
    return sum(int(line.split()[1]) << 10 for line in lines if line.startswith(('VmRSS:', 'VmSwap:')))


def critical():
    """Whether the system itself runs out of memory."""
    if not MAC:
        return False
    level, size = ctypes.c_int(), ctypes.c_size_t(4)
    libc.sysctlbyname(b'kern.memorystatus_vm_pressure_level', ctypes.byref(level), ctypes.byref(size), None, 0)
    return level.value >= 4


class Watch:
    """Looks after all that this process starts, which may take `most` gigabytes."""

    def __init__(self, most=None):
        self.limit, self.peak, self.known, self.why = (most or limit()) * GIGABYTE, 0, {os.getpid()}, None
        self.over = threading.Event()
        threading.Thread(target=self.look, daemon=True).start()

    def look(self):
        while not self.over.wait(PACE):
            # One whose parent is gone is still known from before.
            fresh = list(self.known)
            while fresh:
                fresh = [c for pid in fresh for c in children(pid) if c not in self.known]
                self.known.update(fresh)
            sizes = {pid: size for pid in self.known if (size := taken(pid)) is not None}
            self.known = set(sizes)
            total = sum(sizes.values())
            self.peak = max(self.peak, total)
            if not (self.why or total > self.limit or critical()):
                continue
            worst = sorted(sizes.keys() - {os.getpid()}, key=sizes.get, reverse=True)
            if self.why is None:
                self.why = f'{total / GIGABYTE:.1f} GB of {self.limit / GIGABYTE:.1f}' if total > self.limit else 'the host has no memory left'
                shown = [subprocess.run(['ps', '-o', 'command=', '-p', str(pid)], capture_output=True, text=True).stdout.strip() for pid in worst[:1]]
                print(f'bounded: killed, {self.why}; the biggest was {"".join(shown)[:200]}', file=sys.stderr, flush=True)
            for pid in worst:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass

    def end(self):
        """How much it took at most, in words."""
        self.over.set()
        used = resource.getrusage(resource.RUSAGE_CHILDREN)
        return f'at most {self.peak / GIGABYTE:.1f} GB, {used.ru_utime + used.ru_stime:.0f} s of processor time'


def main():
    if not sys.argv[1:]:
        sys.exit(__doc__)
    started = time.monotonic()
    watch = Watch()
    process = subprocess.Popen(sys.argv[1:])
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda sig, _frame: process.send_signal(sig))
    code = process.wait()
    print(f'bounded: {watch.end()}, {time.monotonic() - started:.0f} s', file=sys.stderr)
    sys.exit(137 if watch.why else 128 - code if code < 0 else code)


if __name__ == '__main__':
    main()
