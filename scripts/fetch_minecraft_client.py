#!/usr/bin/env python3
"""Collect the files of the pinned official client for scripts/minecraft_client.py.

They stand in `.local/minecraft-files` of the main checkout, laid out as the Launcher's own
folder, which is only read: what it has already is copied from there, the rest comes from
Mojang's servers. Every file is checked by its SHA-1. No account is involved.
"""
import concurrent.futures, hashlib, json, pathlib, shutil, sys, urllib.request


sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from minecraft_client import FILES, LAUNCHER, ROOT, allowed  # noqa: E402
from pinned import VERSION  # noqa: E402

ASSETS = 'https://resources.download.minecraft.net/'


def right(path, sha1):
    return path.is_file() and hashlib.sha1(path.read_bytes()).hexdigest() == sha1


def fetch(name, sha1, url):
    """Whether it had to be downloaded; `name` is its place in either folder."""
    target, theirs = FILES / name, LAUNCHER / name
    if right(target, sha1):
        return False
    target.parent.mkdir(parents=True, exist_ok=True)
    made = target.with_name(target.name + '.part')
    if right(theirs, sha1):
        shutil.copyfile(theirs, made)
    else:
        with urllib.request.urlopen(url, timeout=120) as answer:
            made.write_bytes(answer.read())
        if not right(made, sha1):
            raise SystemExit(f'Checksum mismatch: {url}')
    made.replace(target)
    return not right(theirs, sha1)


def main():
    metadata = ROOT / 'research/mojang-version.json'
    data = json.loads(metadata.read_text())
    if data['id'] != VERSION:
        raise SystemExit('research/mojang-version.json does not match priv/version.json')
    place = FILES / 'versions' / VERSION
    place.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(metadata, place / f'{VERSION}.json')

    client, log, index = data['downloads']['client'], data['logging']['client']['file'], data['assetIndex']
    wanted = [(f'versions/{VERSION}/{VERSION}.jar', client['sha1'], client['url']),
              (f"assets/log_configs/{log['id']}", log['sha1'], log['url']),
              (f"assets/indexes/{index['id']}.json", index['sha1'], index['url'])]
    for library in filter(allowed, data['libraries']):
        file = library['downloads']['artifact']
        wanted.append(('libraries/' + file['path'], file['sha1'], file['url']))
    fetch(*wanted[2])
    objects = json.loads((FILES / wanted[2][0]).read_text())['objects']
    for sha1 in sorted({entry['hash'] for entry in objects.values()}):
        wanted.append((f'assets/objects/{sha1[:2]}/{sha1}', sha1, f'{ASSETS}{sha1[:2]}/{sha1}'))
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        downloaded = sum(pool.map(lambda file: fetch(*file), wanted))
    print(f'{len(wanted)} files of Minecraft {VERSION} in {FILES}, {downloaded} downloaded')


if __name__ == '__main__':
    main()
