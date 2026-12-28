"""What a process on this Mac used so far (`proc_pid_rusage`): instructions and cycles, in millions.

    python3 bench/rusage.py PID

Its instructions do not depend on the clock or the kind of core, which on a Mac change with the
load (VMC-100). Its footprint is what it keeps from others: `ps` also counts pages it freed that
macOS has not taken back yet, and misses compressed ones. Elsewhere it prints nothing.
"""
import ctypes
import sys


def usage(pid):
    if sys.platform != 'darwin':
        return None
    # `rusage_info_v4`: a UUID, then 64-bit numbers.
    info = (ctypes.c_uint64 * 64)()
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.proc_pid_rusage(pid, 4, ctypes.byref(info)) != 0:
        return None
    return info[2:]


def used(pid):
    """Instructions and cycles so far, in millions; None where this is not known."""
    if (info := usage(pid)) is None:
        return None
    return info[29] // 1_000_000, info[30] // 1_000_000


def footprint(pid):
    """Memory it has now, in KiB; None where this is not known."""
    return info[7] // 1024 if (info := usage(pid)) else None


if __name__ == '__main__':
    if now := used(int(sys.argv[1])):
        print(*now)
