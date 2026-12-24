#!/usr/bin/env python3
"""Notes which of Mojang's methods each vanilla stage runs, for the checklist (VMC-030).

Usage: checklist_methods.py [--jobs N] [--add STAGE[,STAGE] ...]

Runs the stages with an empty oracle cache and the `MethodTrace` agent in every oracle's
JVM, and writes `scripts/checklist_methods.json`: for each behaviour `ChecklistOracle`
lists, up to two stages whose vanilla side ran it. `--add` traces only the named stages
and adds what they run. World generation and the placement table are left out: they run
for an hour and call blocks that no player touches. All of it takes most of an hour, so it
runs when a ticket adds stages, not in the gate.
"""
import argparse, collections, json, os, pathlib, subprocess, sys, tempfile, zipfile
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from vanilla_stages import STAGES

root = pathlib.Path(__file__).resolve().parent.parent
target = root / 'scripts/checklist_methods.json'
MOST = 2


def oracles(steps):
    return [step[1] for step in steps if step[0] == 'java']


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--jobs', default='4')
    parser.add_argument('--add', nargs='+', default=[])
    parser.add_argument('--traces', help='a directory of traces already made; runs nothing')
    opts = parser.parse_args()
    named = [name for group in opts.add for name in group.split(',')]
    stages = {name: steps for name, steps in dict(STAGES).items()
              if oracles(steps) and (name in named if named else name != 'placement' and not name.startswith('worldgen'))}

    with tempfile.TemporaryDirectory(prefix='valimc-methods-') as made:
        directory = pathlib.Path(opts.traces or made)
        listed = directory / 'listed.json'
        subprocess.run([sys.executable, 'scripts/java_tool.py', 'ChecklistOracle', str(listed)], cwd=root, check=True,
                       stderr=subprocess.DEVNULL)
        if not opts.traces:
            with zipfile.ZipFile(directory / 'agent.jar', 'w') as jar:
                jar.writestr('META-INF/MANIFEST.MF', 'Manifest-Version: 1.0\nPremain-Class: MethodTrace\n\n')
            subprocess.run([sys.executable, 'scripts/check_vanilla.py', '--no-cache', '--skip-tcp', '--jobs', opts.jobs,
                            '--only', ','.join(stages)], cwd=root, check=True,
                           env=dict(os.environ, VALIMC_METHOD_TRACE=str(directory)))
        ran = collections.defaultdict(set)
        for path in directory.glob('*.txt'):
            ran[path.stem.rsplit('-', 1)[0]].update(path.read_text().split('\n'))
        wanted = {name for kind in json.loads(listed.read_text())['behaviours'].values() for name in kind}

    kept = json.loads(target.read_text()) if named and target.exists() else {}
    touched = set()
    for name, steps in stages.items():
        for method in set().union(*(ran[oracle] for oracle in oracles(steps))) & wanted:
            if name not in kept.setdefault(method, []):
                kept[method].append(name)
                touched.add(method)
    # The stages that run the fewest methods say most about each.
    size = collections.Counter(stage for names in kept.values() for stage in names)
    # What was kept lists no more than two a method, so its order stands where nothing is added.
    out = {method: sorted(names, key=lambda stage: (size[stage], stage))[:MOST] if method in touched else names
           for method, names in sorted(kept.items())}
    # A line per method, so that a diff shows which changed.
    target.write_text('{\n' + ',\n'.join(f'{json.dumps(k)}: {json.dumps(v)}' for k, v in out.items()) + '\n}\n')
    print(f'{len(out)} of {len(wanted)} behaviours run in {len(stages)} stages')


if __name__ == '__main__':
    main()
