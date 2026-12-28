#!/usr/bin/env python3
"""Write the committed fact files of `vanilla_stages.py` again from the pinned jar.

Usage: regenerate_facts.py [--jobs N] [STAGE ...]

Every stage that compares an oracle's output with a file under `priv/` (`same` steps)
says how that file is made: this runs those oracle steps and puts the outputs in
place. `generate_protocol.py` comes first, for the packets, registries and items the
other oracles and the build read. For a new Minecraft version; `check_vanilla.py
--regen` only compares.
"""
import argparse, concurrent.futures as cf, pathlib, shutil, subprocess, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import java_tool
from vanilla_stages import INPUTS, STAGES

root = java_tool.root


def wanted(steps):
    """The oracle steps whose outputs reach a committed file, in order, and those outputs."""
    outputs = {step[1]: step[2] for step in steps if step[0] == 'same' and step[2].startswith('priv/')}
    names, chosen = set(outputs), []
    for step in reversed(steps):
        if step[0] in ('java', 'regen') and names & set(step):
            chosen.append(step)
            names |= {arg for arg in step if arg.startswith('@')}
    return chosen[::-1], outputs


def make(stage, steps, java, classpath):
    chosen, outputs = wanted(steps)
    with tempfile.TemporaryDirectory(prefix=f'facts-{stage}-') as scratch:
        place = lambda arg: str(pathlib.Path(scratch) / arg[1:]) if arg.startswith('@') else arg
        for _, oracle, *args in chosen:
            result = subprocess.run([java, '-Xmx3g', *java_tool.JVM_FLAGS, '-cp', classpath, oracle, *map(place, args)],
                                    cwd=root, capture_output=True, text=True)
            if result.returncode:
                trace = [line for line in (result.stdout + result.stderr).splitlines() if 'WARNING' not in line]
                return f'FAIL {stage}: {oracle}\n  ' + '\n  '.join(line[:240] for line in trace[-400:][:14])
        for out, target in outputs.items():
            shutil.copyfile(place(out), root / target)
    return f'{stage}: ' + ', '.join(outputs.values())


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--jobs', type=int, default=3)
    parser.add_argument('stages', nargs='*')
    opts = parser.parse_args()
    stages = [(name, steps) for name, steps in STAGES
              if wanted(steps)[1] and wanted(steps)[0] and (not opts.stages or name in opts.stages)]
    if missing := set(opts.stages) - {name for name, _ in stages}:
        raise SystemExit(f'no facts come from: {", ".join(sorted(missing))}')
    java, classpath = java_tool.compile_tools()
    # An oracle that itself reads fact files waits for them.
    reads = lambda steps: any(path.startswith('priv/') for step in wanted(steps)[0] for path in INPUTS.get(step[1], []))
    failed = False
    for wave in (False, True):
        with cf.ThreadPoolExecutor(opts.jobs) as pool:
            for line in pool.map(lambda item: make(*item, java, classpath), [s for s in stages if reads(s[1]) == wave]):
                failed |= line.startswith('FAIL')
                print(line, flush=True)
    return failed


if __name__ == '__main__':
    sys.exit(main())
