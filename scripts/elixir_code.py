"""What ValiMC's Elixir modules compile to, for `check_vanilla.py --changed`.

`table()` reads a build's `.beam` files and returns `{module: digest}`. A digest covers a module's
code, constants, imports and exports, and not its documentation, debug information or line numbers.
A module that has the digest it had when a stage passed does what it did then, though its file or one
it needs at compile time changed: one that only names the struct of a changed module, say. What it
calls has a digest of its own.
"""
import hashlib, json, os

# The chunks that decide what a module does. `LocT` (private functions' names) and `Line` do not.
CODE = ('AtU8', 'Atom', 'Code', 'StrT', 'ImpT', 'ExpT', 'FunT', 'LitT')
# Trees whose tables are kept.
KEEP = 80


def chunks(data):
    """{name: bytes} of a `.beam` file, or None when it is no plain one."""
    if data[:4] != b'FOR1' or data[8:12] != b'BEAM':
        return None
    found, at = {}, 12
    while at + 8 <= len(data):
        size = int.from_bytes(data[at + 4:at + 8], 'big')
        found[data[at:at + 4].decode('latin-1')] = data[at + 8:at + 8 + size]
        at += 8 + (size + 3) // 4 * 4
    return found


def table(ebin):
    out = {}
    for path in ebin.glob('*.beam'):
        found = chunks(path.read_bytes())
        if found and 'Code' in found:
            digest = hashlib.sha256()
            for name in CODE:
                part = found.get(name, b'')
                digest.update(f'{name} {len(part)} '.encode() + part)
            out[path.stem.removeprefix('Elixir.')] = digest.hexdigest()[:16]
    return out


class Tables:
    """The tables of the git trees that stages ran on, in the main checkout's cache."""

    def __init__(self, directory):
        self.directory, self.known = directory, {}

    def load(self, tree):
        if tree not in self.known:
            try:
                self.known[tree] = json.loads((self.directory / f'{tree}.json').read_text())
            except (OSError, ValueError):
                self.known[tree] = {}
        return self.known[tree]

    def save(self, tree, ebin):
        """Keeps the table of `ebin`, built from `tree`."""
        if not self.load(tree):
            self.known[tree] = table(ebin)
            self.directory.mkdir(parents=True, exist_ok=True)
            temporary = self.directory / f'.{tree}-{os.getpid()}'
            temporary.write_text(json.dumps(self.known[tree]))
            temporary.rename(self.directory / f'{tree}.json')
            for path in sorted(self.directory.glob('*.json'), key=lambda p: p.stat().st_mtime)[:-KEEP]:
                path.unlink(missing_ok=True)

    def same(self, then, now):
        """The modules that compile alike in both trees; none when a table is gone."""
        before, after = self.load(then), self.load(now)
        return {module for module, digest in after.items() if before.get(module) == digest}
