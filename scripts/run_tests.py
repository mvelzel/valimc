#!/usr/bin/env python3
"""Run ExUnit suites in parallel partitions, each in a BEAM of its own.

Usage: run_tests.py [--partitions N] [PATH ...] [-- MIX_TEST_OPTION ...]

    python3 scripts/run_tests.py                     # the full suite
    python3 scripts/run_tests.py test/raid*_test.exs # some files
    python3 scripts/run_tests.py -- --seed 0

The run compiles once, then packs the test files into N partitions (default 6, and
fewer when there is less to do than starting them is worth) of about equal length by the durations of earlier runs, kept in the main checkout's
`.local/test-timings.json`. Partitions share nothing but the build, which none
writes: each has its own operating system process, temporary directory, listening
ports and failure manifest. Tests that change global state therefore still run one
after another within their partition, beside the other partitions' tests.

Each partition's output goes to `.local/test-partitions/N.log`; the run prints every
failure, then the totals. The exit status is 0 only when every partition passed and
reported every file it was given. A run of the full suite takes a heavy-job slot
(`scripts/heavy.py`) unless it already holds one.
"""
import argparse, fcntl, json, os, pathlib, re, signal, subprocess, sys, tempfile, time
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import bounded, heavy, toolchain

root = pathlib.Path(__file__).resolve().parent.parent
logs = root / '.local/test-partitions'
timings = heavy.main_checkout() / '.local/test-timings.json'
# An async file's tests run beside the partition's other async files.
CONCURRENT = 4
# Files under this many seconds run without a heavy-job slot.
SMALL = 30
# Each partition starts a server of its own, which only pays off for so many seconds of tests.
WORTH = 8


def known():
    try:
        return json.loads(timings.read_text())
    except (OSError, ValueError):
        return {}


def estimate(path, durations):
    """Seconds a file adds to its partition."""
    entry = durations.get(path)
    if entry is None:
        return 0.3 if 'async: true' in (root / path).read_text() else 1.0
    return entry['serial'] + entry['async'] / CONCURRENT


def pack(files, count, durations):
    """`files` in `count` lists of about equal length: the longest first, each to the shortest list."""
    parts = [[0.0, []] for _ in range(count)]
    for path in sorted(files, key=lambda f: (-estimate(f, durations), f)):
        part = min(parts, key=lambda p: p[0])
        part[0] += estimate(path, durations)
        part[1].append(path)
    return [sorted(paths) for _, paths in parts if paths]


def save(measured):
    timings.parent.mkdir(parents=True, exist_ok=True)
    with open(timings.with_suffix('.lock'), 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        temporary = timings.with_name(f'.test-timings-{os.getpid()}.json')
        temporary.write_text(json.dumps({**known(), **measured}, indent=1, sort_keys=True) + '\n')
        os.replace(temporary, timings)


def failures(text):
    """The numbered failure blocks of a partition's output."""
    text = re.sub(r'\x1b\[[0-9;]*m', '', text)
    found = re.search(r'^\s+1\) (?:test|property|doctest|Valimc|\S+).*?(?=^Finished in )', text, re.S | re.M)
    return found[0].rstrip() if found else None


def main():
    argv, extra = sys.argv[1:], []
    if '--' in argv:
        argv, extra = argv[:argv.index('--')], argv[argv.index('--') + 1:]
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--partitions', type=int, help='(default: 6, and fewer for a short run)')
    parser.add_argument('paths', nargs='*', help='test files or directories (default: test)')
    opts = parser.parse_args(argv)
    files = set()
    for path in map(pathlib.Path, opts.paths or ['test']):
        found = sorted((root / path).rglob('*_test.exs')) if (root / path).is_dir() else [root / path]
        if not found or not all(f.is_file() for f in found):
            sys.exit(f'run_tests: no test file at {path}')
        files |= {f.resolve().relative_to(root).as_posix() for f in found}
    durations = known()
    slot = None
    if not os.environ.get('VALIMC_HEAVY_HELD') and sum(estimate(f, durations) for f in files) > SMALL:
        slot = heavy.acquire(sys.argv)
        os.environ['VALIMC_HEAVY_HELD'] = '1'
        os.nice(heavy.NICENESS)
    started, watch = time.monotonic(), bounded.Watch()
    environment = dict(os.environ, MIX_ENV='test', **toolchain.environment())
    if subprocess.run(['mix', 'compile'], cwd=root, env=environment).returncode:
        return 1
    compiled = time.monotonic()
    logs.mkdir(parents=True, exist_ok=True)
    for old in logs.glob('*'):
        old.unlink()
    count = opts.partitions or min(6, round(sum(estimate(f, durations) for f in files) / WORTH))
    parts = pack(files, max(1, count), durations)
    running = []
    for number, part in enumerate(parts, 1):
        # Idle schedulers of one BEAM must not spin on the cores the others need.
        env = dict(environment, VALIMC_TEST_REPORT=str(logs / f'{number}.jsonl'),
                   VALIMC_TEST_FAILURES=str(logs / f'{number}.failed'),
                   ELIXIR_ERL_OPTIONS='+sbwt none +sbwtdcpu none +sbwtdio none '
                                      + os.environ.get('ELIXIR_ERL_OPTIONS', ''))
        with (logs / f'{number}.log').open('w') as log:
            running.append(subprocess.Popen(['mix', 'test', '--no-compile', '--no-deps-check', *extra, *part],
                                            cwd=root, env=env, stdin=subprocess.DEVNULL,
                                            stdout=log, stderr=subprocess.STDOUT, start_new_session=True))

    def stop(*_):
        for process in running:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, stop)
    try:
        codes = [process.wait() for process in running]
    except KeyboardInterrupt:
        stop()
        return 130
    measured, tests, failed, broken = {}, 0, [], []
    for number, (part, code) in enumerate(zip(parts, codes), 1):
        report = logs / f'{number}.jsonl'
        rows = [json.loads(line) for line in report.read_text().splitlines()] if report.exists() else []
        done = next((row for row in rows if 'done' in row), None)
        ran = {row['file'] for row in rows if 'module' in row}
        for row in rows:
            if 'module' in row:
                entry = measured.setdefault(row['file'], {'serial': 0.0, 'async': 0.0})
                entry['async' if row['async'] else 'serial'] += round(row['seconds'], 3)
        mine = [f"{row['failed']} {row['name']}" for row in rows if 'failed' in row and 'name' in row]
        failed += mine
        tests += done['tests'] if done else 0
        missing = sorted(set(part) - ran) if not extra else []
        text = (logs / f'{number}.log').read_text(errors='replace')
        if done is None or missing or (code and not mine):
            broken.append(number)
            print(f'\n== partition {number} exited {code}'
                  + (f' without running {", ".join(missing)}' if missing else '') + ' ==')
            print('\n'.join(text.splitlines()[-60:]))
        elif mine:
            print(f'\n== partition {number} ==\n{failures(text) or text[-8000:]}')
        print(f'partition {number}: {len(part)} files, {done["tests"] if done else 0} tests, '
              f'{(done["micros"] if done else 0) / 1e6:.0f}s, exit {code}')
    if not failed and not broken and not extra:
        save(measured)
    for name in failed:
        print(f'FAILED {name}')
    ok = not failed and not broken and not any(codes)
    print(f'{"PASS" if ok else "FAIL"}: {tests} tests in {len(files)} files, {len(failed)} failed, '
          f'{len(parts)} partitions, {time.monotonic() - compiled:.0f}s'
          f' (compile {compiled - started:.0f}s), {watch.end()}; logs in {logs.relative_to(root)}')
    if slot:
        slot.close()
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
