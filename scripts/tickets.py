#!/usr/bin/env python3
"""The tickets by status: each ticket's `Status:` line is the only place its status is kept.

    python3 scripts/tickets.py                 # every open ticket, by status
    python3 scripts/tickets.py --all TEXT      # tickets of any status whose title has TEXT
    python3 scripts/tickets.py --tidy          # file tickets by status, links rewritten

Done tickets live in `docs/tickets/done/`, all others in `docs/tickets/`. Set a
ticket's status, then run `--tidy`: it moves the file and rewrites every relative
link to it and in it. `lint_docs.py` fails while a ticket is misfiled.
"""
import argparse, os, pathlib, re, sys

root = pathlib.Path(__file__).resolve().parent.parent
TICKETS = root / 'docs/tickets'
DONE = TICKETS / 'done'
STATUSES = ('In progress', 'Awaiting client', 'Planned', 'Foundation', 'Parked', 'Done')
LINK = re.compile(r'(\]\()([^)#\s]+)((?:#[^)]*)?\))')


def field(text, name):
    found = re.search(rf'^{name}: (.+)$', text, re.M)
    return found[1].strip() if found else ''


def tickets():
    """Every ticket's path and text."""
    paths = [*TICKETS.glob('VMC-*.md'), *DONE.glob('VMC-*.md')]
    return {path: path.read_text() for path in sorted(paths, key=lambda p: p.stem)}


def home(path, text):
    return (DONE if field(text, 'Status') == 'Done' else TICKETS) / path.name


def misfiled():
    return {path: home(path, text) for path, text in tickets().items() if home(path, text) != path}


def tidy():
    moves = misfiled()
    if clash := [new for new in moves.values() if new.exists()]:
        sys.exit(f'two files for one ticket: {", ".join(p.name for p in clash)}')
    DONE.mkdir(exist_ok=True)
    pages = [*(root / 'docs').rglob('*.md'), root / 'README.md', root / 'AGENTS.md']
    for page in pages:
        text = page.read_text()
        here = moves.get(page, page)

        def link(match):
            if '://' in match[2]:
                return match[0]
            target = pathlib.Path(os.path.normpath(page.parent / match[2]))
            if target not in moves and here == page:
                return match[0]
            return match[1] + os.path.relpath(moves.get(target, target), here.parent) + match[3]

        if (new := LINK.sub(link, text)) != text:
            page.write_text(new)
    for old, new in moves.items():
        old.rename(new)
    print(f'{len(moves)} tickets moved')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('text', nargs='?', default='')
    parser.add_argument('--all', action='store_true', help='Done tickets too')
    parser.add_argument('--tidy', action='store_true')
    args = parser.parse_args()
    if args.tidy:
        return tidy()
    found = tickets()
    for status in STATUSES if args.all else STATUSES[:-1]:
        rows = [(path, text.splitlines()[0].lstrip('# '), field(text, 'Milestone'))
                for path, text in found.items() if field(text, 'Status') == status]
        rows = [row for row in rows if args.text.lower() in row[1].lower()]
        if rows:
            print(f'{status} ({len(rows)})')
            for _, title, milestone in rows:
                print(f'  {title}' + (f'  [{milestone.split(",")[0]}]' if milestone else ''))


if __name__ == '__main__':
    main()
