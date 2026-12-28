"""What the native library's functions compile to, for `check_vanilla.py --changed`.

`table()` builds the NIF crate once more, only as far as rustc's LLVM IR, before LLVM
optimises or inlines anything, and returns `{function: digest}`. A digest covers the
function's instructions and all the constants, statics, vtables and uninstrumented helpers
they reach, so it changes with a type's layout, a trait's dispatch, a macro or a constant
as it does with the function's own lines, and not with comments, names of locals or line
numbers. The functions a stage's checks ran come from the instrumented build the checks run
on (`Valimc.Native.native_functions_run/0`); a stage whose functions all have the digests
they had when it passed runs the same native code. A function without a counter of its own
(rustc inlined it, or `coverage(off)`) counts as part of each function that names it.
"""
import collections, concurrent.futures as cf, functools, hashlib, json, os, pathlib, pickle, re, shutil, subprocess, sys, threading

root = pathlib.Path(__file__).resolve().parent.parent
FLAGS = '-Cinstrument-coverage -Csymbol-mangling-version=v0'
# Raise it when what a digest covers or how the IR is read changes.
FORMAT = 6
# Native trees whose tables are kept.
KEEP = 80
SYMBOL = r'"(?:[^"\\]|\\.)*"|[\w$.]+'
# Coverage bookkeeping and what every library load runs, whatever a stage does: `nif_init` and the
# constructors that list the NIFs, which count themselves when called.
IGNORED = re.compile(r'__llvm|__cov|__prof|llvm\.(?:used|compiler\.used|instrprof)|nif_init|\d_{3}ctor$')
# `rustler::atoms!`: an atom more or less moves the others in the struct that holds them.
ATOMS = re.compile(r'5atoms\d*\w*?(?:12RustlerAtoms|\d+(\w+)$)|12RustlerAtoms')


def environment(kind):
    """Cargo's settings for the `cover` (what checks run) or `ir` build, each with its own target."""
    return {
        'CARGO_TARGET_DIR': str(root / f'native/target/{kind}'),
        'CARGO_PROFILE_RELEASE_LTO': 'false',
        'CARGO_PROFILE_RELEASE_CODEGEN_UNITS': '16',
        'CARGO_PROFILE_RELEASE_INCREMENTAL': 'true',
        'RUSTFLAGS': FLAGS + (' --cfg valimc_coverage' if kind == 'cover' else
                              ' --cfg valimc_coverage -Cno-prepopulate-passes --emit=llvm-ir'),
        'RUSTC_BOOTSTRAP': 'valimc_core',
        'LLVM_PROFILE_FILE': '/dev/null',
    }


@functools.cache
def version():
    """What besides `native/` decides what it compiles to."""
    compiler = subprocess.run(['rustc', '-vV'], cwd=root / 'native', capture_output=True, text=True).stdout
    return hashlib.sha256(f'{FORMAT} {FLAGS} {compiler}'.encode()).hexdigest()[:8]


def table(env=None, again=False):
    """{function: digest} for the native code as it is in the working copy, or None when it does not
    compile. Cargo rebuilds what changed; a crate it does not rebuild keeps its parsed IR."""
    settings = environment('ir')
    home = pathlib.Path(settings['CARGO_TARGET_DIR'])
    parsed = home / f'parsed-{version()}'
    built = subprocess.run(['cargo', 'rustc', '--release', '--quiet', '--features', 'parity', '--message-format=json'],
                           cwd=root / 'native/valimc_nif', env={**os.environ, **(env or {}), **settings},
                           stdout=subprocess.PIPE, text=True)
    if built.returncode:
        return None
    # The crates of this build: name and hash, the root crate's name only.
    current = {pathlib.Path(name).name.split('.')[0].removeprefix('lib')
               for message in map(json.loads, built.stdout.splitlines())
               if message['reason'] == 'compiler-artifact'
               and not {'proc-macro', 'custom-build'} & set(message['target']['kind'])
               for name in message['filenames']}
    parsed.mkdir(exist_ok=True)
    crates = collections.defaultdict(list)
    for path in home.glob('release/build/*/*/out/*.ll'):
        crates[path.name.split('.')[0]].append(path)
    with cf.ProcessPoolExecutor() as pool:
        for crate in current & set(crates):
            paths = crates[crate]
            entries = collections.defaultdict(list)
            for found in pool.map(read, sorted(paths), chunksize=4):
                for symbol, entry in found.items():
                    if entry not in entries[symbol]:
                        entries[symbol].append(entry)
            temporary = parsed / f'.{crate}.tmp'
            temporary.write_bytes(pickle.dumps(dict(entries)))
            temporary.rename(parsed / f'{crate}.pickle')
            for path in paths:
                path.unlink()
    if current - {path.stem for path in parsed.glob('*.pickle')}:
        # A crate was built without being read here (an interrupted run).
        shutil.rmtree(home)
        if again:
            raise RuntimeError(f'cargo left no LLVM IR where it is looked for, under {home}')
        return table(env, again=True)
    entries = collections.defaultdict(list)
    for path in sorted(parsed.glob('*.pickle')):
        if path.stem not in current:
            path.unlink()
            continue
        for symbol, found in pickle.loads(path.read_bytes()).items():
            entries[symbol] += [entry for entry in found if entry not in entries[symbol]]
    return digests(entries)


def identity(symbol):
    """LLVM's number for a function, as `native_functions_run/0` gives it."""
    return int.from_bytes(hashlib.md5(symbol.encode()).digest()[:8], 'little')


class Tables:
    """The tables of the native trees that stages ran on, in the main checkout's cache:
    {function's number: [digest, symbol]} by the git tree of `native/`."""

    def __init__(self, directory, env):
        self.directory, self.env, self.known, self.guard = directory, env, {}, threading.Lock()

    def path(self, tree):
        return self.directory / f'{tree}.json'

    def load(self, tree):
        if tree not in self.known:
            try:
                self.known[tree] = json.loads(self.path(tree).read_text())
            except (OSError, ValueError):
                self.known[tree] = None
        return self.known[tree]

    def build(self, tree, current):
        """The working copy's table while its `native/` is `tree` (`current()` tells), or None when it
        does not compile or was edited meanwhile."""
        with self.guard:
            if tree and not self.load(tree):
                found = table(self.env)
                if found is not None and current() == tree:
                    self.directory.mkdir(parents=True, exist_ok=True)
                    temporary = self.directory / f'.{tree}-{os.getpid()}'
                    self.known[tree] = {str(identity(s)): [digest, s] for s, digest in found.items()}
                    temporary.write_text(json.dumps(self.known[tree]))
                    temporary.rename(self.path(tree))
                    old = sorted(self.directory.glob('*.json'), key=lambda p: p.stat().st_mtime)
                    for path in old[:-KEEP]:
                        path.unlink(missing_ok=True)
            return self.load(tree) if tree else None

    def differs(self, run, then, now):
        """A function of `run` (numbers) that compiles differently in tree `now` than in `then`; ''
        when none does, None when either tree's table is gone or does not know a function."""
        before, after = self.load(then), self.load(now)
        if not before or not after or any(n not in before for n in run):
            return None
        return next((before[n][1] for n in run if n not in after or after[n][0] != before[n][0]), '')


# Names that only number what they hold.
NUMBERED = re.compile(r'(?:alloc_|anon\.|vtable\.|switch\.|\.L|str\.)')
COUNTED = '#counted'
# What LLVM adds to a private function's name when another unit uses it: a number that differs by worktree.
# On a numbered constant it tells one file's from another's, so there it stays.
PROMOTED = re.compile(r'(@"?_R[\w$.]*?)\.llvm\.\d+')
# A source position: a constant of a file's name, its length, a line and a column.
POSITION = '<{ ptr, [16 x i8] }>'


# How a definition is shared between the units rustc splits a crate into, which an edit elsewhere can move.
LINKAGE = re.compile(r'^(define |)(?:(?:private|internal|available_externally|linkonce_odr|weak_odr|external|hidden|'
                     r'dso_local|unnamed_addr|local_unnamed_addr) )+')


# A type a file names or numbers itself, and the element type of an address: its stride.
TYPE = re.compile(r'%(?:"[^"]*"|[\w.$]+)')
ELEMENT = re.compile(r'(?<=getelementptr )((?:inbounds |nuw |nusw )*)([%\[{<].*?)(?=, ptr [%@\w(])')


def clean(line):
    """An instruction or definition without what does not change what it does."""
    line = LINKAGE.sub(r'\1', line)
    line = re.sub(r'(?:, )?!\w[\w.]*(?: ![\w]+| !\{[^}]*\})?', '', line)
    return re.sub(r' #\d+', '', line).strip()


def short(text):
    return hashlib.sha256(text.encode()).hexdigest()[:20]


def read(path):
    """{symbol: (digest of its text without names, the symbols it names in order, kind)} of an IR file; the
    kind is `code` for an instrumented function, else `position`, `file` (a source file's name) or ''.
    `COUNTED` names the functions whose counters it holds."""
    out, name, body, counted, types, own = {}, None, [], set(), {}, set()

    def layout(match):
        """A type's layout in place of its name."""
        named = match[0]
        if types.get(named, '')[:1] in ('{', '<', '['):
            types[named] = 'T' + short(TYPE.sub(layout, types[named]))
        return types.get(named, named)

    def add(symbol, text, kind):
        names = tuple(sys.intern(n.strip('"')) for n in re.findall('@(' + SYMBOL + ')', text))
        out[symbol] = (short(re.sub('@(?:' + SYMBOL + ')', '@', text)), names, kind)

    for line in open(path, encoding='utf-8', errors='replace'):
        line = PROMOTED.sub(r'\1', line)
        if '%"' in line or 'getelementptr' in line:
            line = ELEMENT.sub(lambda m: m[1] + TYPE.sub(layout, m[2]), line)
        if name is not None:
            if line == '}\n':
                # A function without a counter of its own holds others', inlined into it.
                counters = {n for x in body for n in re.findall(r'@"?__profc_([\w$.]+)', x)}
                counted |= counters
                add(name, '\n'.join(clean(x) for x in body if '@__prof' not in x), 'code' if name in counters else '')
                name = None
            elif line[0] != ';':
                body.append(line)
        elif line[0] == '%':
            named, _, text = line.partition(' = type ')
            types[named] = text.strip()
        elif line.startswith('define '):
            name, body = re.search('@(' + SYMBOL + ')', line)[1].strip('"'), [line]
        elif line.startswith('@'):
            symbol, _, text = line.partition(' = ')
            symbol = symbol[1:].strip('"')
            if NUMBERED.match(symbol) and text.startswith(('private ', 'internal ')):
                own.add(symbol)
            if not IGNORED.search(symbol):
                add(symbol, clean(TYPE.sub(layout, text)), 'position' if POSITION in text else 'file' if '.rs' in text else '')
    # Each file numbers its private constants from 0.
    here = {symbol: f'{symbol} {path.name}' for symbol in own}
    out = {here.get(symbol, symbol): (text, tuple(here.get(n, n) for n in names), kind)
           for symbol, (text, names, kind) in out.items()}
    out[COUNTED] = ('', tuple(sorted(counted)), '')
    return out


def digests(entries):
    """{function: digest} of the instrumented functions of {symbol: its definitions}; `inlined` for one that
    only exists in its callers, whose digests then cover it."""
    counted = {n for _, names, _ in entries.pop(COUNTED) for n in names}
    code = {s for s, found in entries.items() if any(kind == 'code' for *_, kind in found)}
    held = {}

    def content(symbol):
        """What a numbered constant holds, in place of its name; a source position holds nothing."""
        if symbol not in held:
            held[symbol] = 'itself'
            _, names, kind = entries[symbol][0]
            position = kind == 'position' and any(n in entries and entries[n][0][2] == 'file' for n in names)
            held[symbol] = 'position' if position else whole(symbol)
        return held[symbol]

    def whole(symbol):
        return short('\0'.join(sorted({
            ' '.join([text, *(content(n) if n in entries and NUMBERED.match(n) else n for n in names)])
            for text, names, _ in entries[symbol]})))

    own = {s: whole(s) for s in entries}

    def inner(symbol):
        """The helpers and statics a symbol names, also through its numbered constants."""
        return [n for n in dict.fromkeys(n for _, names, _ in entries[symbol] for n in names)
                if n in entries and n not in code and not ATOMS.search(n)]

    # Each symbol's digest covers its own text and the digests of those it names; symbols that reach
    # one another share one (Tarjan's strongly connected components).
    reach, order, low, stack = {}, {}, {}, []
    for start in entries:
        if start in order:
            continue
        order[start] = low[start] = len(order)
        stack.append(start)
        path = [(start, inner(start), iter(inner(start)))]
        while path:
            symbol, named, left = path[-1]
            for other in left:
                if other not in order:
                    order[other] = low[other] = len(order)
                    stack.append(other)
                    names = inner(other)
                    path.append((other, names, iter(names)))
                    break
                if other not in reach:
                    low[symbol] = min(low[symbol], order[other])
            else:
                path.pop()
                if path:
                    low[path[-1][0]] = min(low[path[-1][0]], low[symbol])
                if low[symbol] == order[symbol]:
                    members = stack[(at := len(stack) - 1 - stack[::-1].index(symbol)):]
                    del stack[at:]
                    parts = {'' if NUMBERED.match(m) else own[m] for m in members}
                    parts |= {reach[n] for m in members for n in inner(m) if n in reach}
                    found = short(' '.join(sorted(parts - {''})))
                    reach.update(dict.fromkeys(members, found))
    return {s: 'inlined' for s in counted - code} | {s: 'any' if IGNORED.search(s) or ATOMS.search(s) else reach[s][:12] for s in code}
