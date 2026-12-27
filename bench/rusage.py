"""What a process on this Mac used so far (`proc_pid_rusage`): instructions and cycles, in millions.

    python3 bench/rusage.py PID

Its instructions do not depend on the clock or the kind of core, which on a Mac change with the
load (VMC-100). Elsewhere it prints nothing.
"""
import ctypes, sys

if sys.platform == 'darwin':
    # `rusage_info_v4`: a UUID, then 64-bit numbers.
    info = (ctypes.c_uint64 * 64)()
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.proc_pid_rusage(int(sys.argv[1]), 4, ctypes.byref(info)) == 0:
        print(info[2 + 29] // 1_000_000, info[2 + 30] // 1_000_000)
