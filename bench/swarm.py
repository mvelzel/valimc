#!/usr/bin/env python3
"""Many clients on a real server, and the record to run the same again (VMC-056f, VMC-057b).

    python3 scripts/heavy.py --measure python3 bench/swarm.py run together --players 100 --server valimc=RELEASE
    python3 scripts/heavy.py --measure python3 bench/swarm.py run apart build --players 50 100 200 --server ...
    python3 scripts/heavy.py --measure python3 bench/swarm.py again RECORD.json [--server ...]
    python3 scripts/heavy.py --measure python3 bench/swarm.py run together --players 200 400 800 --to-limit --server ...
    python3 bench/swarm.py show RECORD.json...
    python3 bench/swarm.py list

A server is a name and what starts it: `valimc=` a release directory (`mix release`), `steel=`
and `pumpkin=` their programs, any other name a server jar. On a Mac every server but ValiMC
runs where no other computer reaches it and it reaches none: SteelMC listens on every address
and Pumpkin reports home. Each run makes a new world in a new directory, writes one
`server.properties` that every server reads, joins the clients of `bench/swarm`, lets them
play until the views are there and the warm-up is over, and measures. With `--restart` it then
stops the server (`stop`) or kills it (`crash`), starts it on the same world, and has everyone
join again to see that places, inventories and blocks are as they were. What the clients saw
is comparable between servers. `/tick query` is each server's own count of its ticks: a
tick is the whole server in vanilla, one group of sections in ValiMC.

The record holds the workload, the settings, the revision and the host with the results,
in `bench/results/swarm/`, so `again` needs nothing else. Nothing here names a winner: read
[measurements](../docs/performance.md) before comparing.
"""
import argparse, ctypes, datetime, gzip, hashlib, json, os, pathlib, platform, re, shutil, signal, socket, struct, subprocess, sys, tempfile, threading, time

import rusage

ROOT = pathlib.Path(__file__).resolve().parent.parent
RESULTS = ROOT / 'bench/results/swarm'
TARGET = ROOT / 'native/target/swarm'
# Minecraft 26.3's.
DATA_VERSION = 5023
PACKETS = ROOT / 'priv/protocol/packets.json'
# Pumpkin follows the newest Minecraft and takes no other client.
NEWER = {'pumpkin': ROOT / 'bench/swarm/protocol_26_4_1.json'}
# Nothing leaves this computer (macOS).
NO_NETWORK = ('(version 1)(allow default)(deny network-outbound)'
              '(allow network-outbound (remote ip "localhost:*"))(allow network-outbound (remote unix))')

# On vanilla's flat world the ground ends below y -60.
FLAT = {'level-type': 'minecraft:flat'}
SAFE = 'effect give @s minecraft:resistance infinite 4 true'
GROUND = [SAFE, 'tp @s {x} -60 {z}']


def land(within):
    return [SAFE, f'spreadplayers {{x}} {{z}} 0 {within} false @s']



WORKLOADS = {
    'join': {
        'about': 'Everyone joins at once, in one place on flat ground, and stands there.',
        # Fast enough to be at once; a Mac refuses what comes while 128 wait to be accepted.
        'join_per_second': 200, 'spacing': 2, 'commands': GROUND, 'properties': FLAT},
    'together': {
        'about': 'Everyone within sight of everyone, walking and swinging, on flat ground.',
        'join_per_second': 20, 'spacing': 2, 'motion': 'walk', 'speed': 4.3, 'radius': 1,
        'commands': GROUND, 'properties': FLAT},
    'build': {
        'about': 'Builders side by side: each places or breaks a block four times a second.',
        'join_per_second': 20, 'spacing': 8, 'build_every': 5,
        'commands': ['gamemode creative', 'tp @s {x} -60 {z}'], 'properties': FLAT},
    'apart': {
        'about': 'Everyone alone in a generated world at night, 400 blocks from the next, with the mobs that come.',
        'join_per_second': 5, 'spacing': 400, 'join_seconds': 600, 'warm_seconds': 30,
        'first_commands': ['time set midnight'], 'commands': land(100), 'properties': {}},
    'far': {
        'about': 'As `apart`, 2,000 blocks from the next: far enough to have nothing to do with each other.',
        'like': 'apart', 'spacing': 2000, 'commands': land(500)},
    'explore': {
        'about': 'Everyone flies straight on at 10 blocks a second into terrain nobody has seen.',
        'join_per_second': 5, 'spacing': 400, 'join_seconds': 600, 'motion': 'fly', 'speed': 10,
        'commands': ['gamemode creative', 'tp @s {x} 200 {z}'], 'properties': {}},
    'slow': {
        'about': 'As `together`, while a tenth of the clients read only 20 kB a second.',
        'like': 'together', 'slow_share': 0.1},
    'leaving': {
        'about': 'As `together`, while each client breaks off after 5 to 8 seconds and joins again.',
        'like': 'together', 'churn_seconds': 5, 'join_seconds': 30, 'reset': True, 'rejoin': True},
}


def workload(name, players, changes):
    work = dict(WORKLOADS[name])
    if like := work.pop('like', None):
        work = WORKLOADS[like] | work
    work = {'seconds': 60, 'warm_seconds': 10, 'view': 10} | work | {'name': name, 'players': players}
    if share := work.pop('slow_share', None):
        work['slow_readers'] = max(1, round(players * share))
    return work | changes


def properties(work, port, rcon):
    """One file for every server; what differs is only what the workload names."""
    return {
        'server-ip': '127.0.0.1', 'server-port': port, 'online-mode': 'false',
        'enforce-secure-profile': 'false', 'max-players': work['players'] + 10,
        'enable-rcon': 'true', 'rcon.port': rcon, 'rcon.password': 'swarm',
        'broadcast-rcon-to-ops': 'false', 'broadcast-console-to-ops': 'false',
        'gamemode': 'survival', 'difficulty': 'normal', 'spawn-protection': 0, 'allow-flight': 'true',
        'view-distance': work['view'], 'simulation-distance': work.get('simulation', 10),
        'level-seed': '20261225', 'level-name': 'world',
    } | work.get('properties', {})


def steel_files(folder, settings):
    """SteelMC's own files for the same settings; whoever joins may use every command."""
    config = folder / 'config'
    config.mkdir()
    flat = settings.get('level-type') == 'minecraft:flat'
    (config / 'config.toml').write_text(f'''[server]
server_port = {settings['server-port']}
max_players = {settings['max-players']}
view_distance = {settings['view-distance']}
simulation_distance = {settings['simulation-distance']}
online_mode = false
encryption = false
allow_flight = true
motd = "Swarm"
use_favicon = false
favicon = "config/favicon.png"
enforce_secure_chat = false
max_chained_neighbor_updates = 1000000
allow_extended_view_distance = false

[server.compression]
threshold = 256
level = 4
''')
    (config / 'worlds.toml').write_text(f'''save_path = "saves"
seed = "{settings['level-seed']}"
default_gamemode = "{settings['gamemode']}"
difficulty = "{settings['difficulty']}"

[storage]
type = "steel:disk"

[player_storage]
type = "steel:disk"

[domains.minecraft]
default = true

[[domains.minecraft.worlds]]
name = "overworld"
generator = "minecraft:{'flat' if flat else 'overworld'}"
default = true
''')
    (config / 'permission').mkdir()
    (config / 'permission/groups.toml').write_text('''default_groups = ["owners"]
op_group = "owners"
command_block_groups = ["owners"]

[groups.owners]
priority = 0
inherits = []
allow = ["#minecraft:owners", "#minecraft:admins", "#minecraft:gamemasters", "#minecraft:moderators", "#minecraft:all"]
deny = []
metadata = []
''')


def pumpkin_files(folder, settings):
    """Pumpkin's one file; it fills in what is missing. A flat world it makes only from a
    world that says so."""
    (folder / 'pumpkin.toml').write_text(f'''seed = "{settings['level-seed']}"
default_difficulty = "Normal"
default_gamemode = "Survival"
spawn_protection = 0
allow_flight = true

[networking.java]
address = "127.0.0.1:{settings['server-port']}"
encryption = false
online_mode = false
max_players = {settings['max-players']}
view_distance = {settings['view-distance']}
simulation_distance = {settings['simulation-distance']}

[networking.java.compression]
enabled = true
threshold = 256
level = 4

[networking.bedrock]
enabled = false

[commands]
use_tty = false
default_op_level = 4

[plugins]
enabled = false

[telemetry]
enabled = false

[update_checker]
enabled = false
''')
    if settings.get('level-type') == 'minecraft:flat':
        place = folder / 'world/data/minecraft'
        place.mkdir(parents=True)
        dimension = lambda kind, generator: {'type': f'minecraft:{kind}', 'generator': generator}
        noise = lambda name, source: {'type': 'minecraft:noise', 'settings': f'minecraft:{name}', 'biome_source': source}
        flat = {'type': 'minecraft:flat', 'settings': {
            'biome': 'minecraft:plains', 'features': False, 'lakes': False,
            'layers': [{'block': 'minecraft:bedrock', 'height': 1}, {'block': 'minecraft:dirt', 'height': 2},
                       {'block': 'minecraft:grass_block', 'height': 1}],
            'structure_overrides': ['minecraft:strongholds', 'minecraft:villages']}}
        write_nbt(place / 'world_gen_settings.dat', {'DataVersion': DATA_VERSION, 'data': {
            'seed': Long(settings['level-seed']), 'generate_features': True, 'bonus_chest': False,
            'dimensions': {
                'minecraft:overworld': dimension('overworld', flat),
                'minecraft:the_nether': dimension('the_nether', noise('nether', {
                    'type': 'minecraft:multi_noise', 'preset': 'minecraft:nether'})),
                'minecraft:the_end': dimension('the_end', noise('end', {'type': 'minecraft:the_end'}))}}})


REWRITES = {'steel': steel_files, 'pumpkin': pumpkin_files}


class Long(int):
    pass


def write_nbt(path, value):
    text = lambda word: struct.pack('>H', len(word)) + word.encode()

    def tag(value):
        if isinstance(value, bool):
            return 1, struct.pack('>b', value)
        if isinstance(value, Long):
            return 4, struct.pack('>q', value)
        if isinstance(value, int):
            return 3, struct.pack('>i', value)
        if isinstance(value, str):
            return 8, text(value)
        if isinstance(value, list):
            parts = [tag(each) for each in value]
            return 9, struct.pack('>bi', parts[0][0] if parts else 0, len(parts)) + b''.join(body for _, body in parts)
        parts = [(name, *tag(each)) for name, each in value.items()]
        return 10, b''.join(bytes([kind]) + text(name) + body for name, kind, body in parts) + b'\0'

    kind, body = tag(value)
    path.write_bytes(gzip.compress(bytes([kind]) + text('') + body))


def offline_uuid(name):
    digest = bytearray(hashlib.md5(f'OfflinePlayer:{name}'.encode()).digest())
    digest[6] = digest[6] & 15 | 0x30
    digest[8] = digest[8] & 63 | 0x80
    text = digest.hex()
    return '-'.join([text[:8], text[8:12], text[12:16], text[16:20], text[20:]])


def free_ports(count):
    probes = [socket.socket() for _ in range(count)]
    try:
        for probe in probes:
            probe.bind(('127.0.0.1', 0))
        return [probe.getsockname()[1] for probe in probes]
    finally:
        for probe in probes:
            probe.close()


class Rcon:
    def __init__(self, port):
        self.socket = socket.create_connection(('127.0.0.1', port), 60)
        self.packet(3, 'swarm')

    def packet(self, kind, text):
        body = struct.pack('<ii', 1, kind) + text.encode() + b'\0\0'
        self.socket.sendall(struct.pack('<i', len(body)) + body)
        length = struct.unpack('<i', self.exactly(4))[0]
        return self.exactly(length)[8:-2].decode(errors='replace')

    def exactly(self, count):
        data = b''
        while len(data) < count:
            part = self.socket.recv(count - len(data))
            if not part:
                raise ConnectionError('RCON closed')
            data += part
        return data

    def run(self, command):
        with self.socket:
            return re.sub('§.', '', self.packet(2, command))


def used(pid):
    """CPU seconds, MiB in memory and millions of instructions (on a Mac) of a process and all below it."""
    mine = processes(pid)
    instructions = sum((rusage.used(each) or (0, 0))[0] for each in mine)
    memory = sum(rusage.footprint(each) or row[2] for each, row in mine.items())
    return sum(row[1] for row in mine.values()), memory / 1024, instructions


def host_seconds():
    """The processor time everything on this host has used."""
    if sys.platform == 'darwin':
        libc, ticks, count = ctypes.CDLL(None), (ctypes.c_uint32 * 4)(), ctypes.c_uint32(4)
        libc.host_statistics(libc.mach_host_self(), 3, ticks, ctypes.byref(count))
        user, system, _idle, nice = ticks
    else:
        user, nice, system = map(int, pathlib.Path('/proc/stat').read_text().split()[1:4])
    return (user + system + nice) / os.sysconf('SC_CLK_TCK')


def since(before):
    # macOS counts in 32 bits.
    return (host_seconds() - before) % (2 ** 32 / os.sysconf('SC_CLK_TCK'))


def family(pid):
    return list(processes(pid))


def processes(pid):
    rows = subprocess.run(['ps', '-Ao', 'pid=,ppid=,time=,rss='], capture_output=True, text=True).stdout
    table = {}
    for row in rows.splitlines():
        child, parent, spent, rss = row.split()
        seconds = 0.0
        for part in re.split('[-:]', spent):
            seconds = seconds * 60 + float(part)
        table[int(child)] = (int(parent), seconds, int(rss))
    mine, before = {pid}, set()
    while mine != before:
        before = set(mine)
        mine |= {child for child, (parent, *_) in table.items() if parent in mine}
    return {each: table[each] for each in mine if each in table}


def start(kind, target, folder, java, cores):
    environment = {key: value for key, value in os.environ.items() if not key.startswith('VALIMC_')}
    if kind == 'valimc':
        command = [str(pathlib.Path(target).resolve() / 'bin/valimc'), 'start']
        environment |= {'RELEASE_NODE': 'swarm@127.0.0.1', 'VALIMC_CONSOLE': 'false', 'VALIMC_WORLD': 'world'}
        if cores:
            environment['ERL_FLAGS'] = f'+S {cores}:{cores} +SDcpu {cores}:{cores}'
    elif kind in REWRITES:
        if cores:
            sys.exit(f'{kind} takes the cores it finds; limit the host instead')
        command = [str(pathlib.Path(target).resolve())]
    else:
        if not (folder / 'eula.txt').exists():
            sys.exit('Another server starts only once its EULA is accepted: --accept-eula says so.')
        if cores:
            java = [*java, f'-XX:ActiveProcessorCount={cores}']
        command = [*java, '-jar', str(pathlib.Path(target).resolve()), 'nogui']
    if kind != 'valimc' and sys.platform == 'darwin':
        library = TARGET / 'only_here.dylib'
        subprocess.run(['cc', '-O2', '-dynamiclib', '-o', library, ROOT / 'bench/swarm/only_here.c'], check=True)
        command = ['sandbox-exec', '-p', NO_NETWORK, '/usr/bin/env', f'DYLD_INSERT_LIBRARIES={library}', *command]
    log = (folder / 'server.log').open('w')
    return subprocess.Popen(command, cwd=folder, env=environment, stdin=subprocess.PIPE, text=True,
                            stdout=log, stderr=subprocess.STDOUT)


def typed(server, folder, command):
    """A command on the server's own console, and what it wrote in the next second."""
    log = folder / 'server.log'
    before = log.stat().st_size
    server.stdin.write(command + '\n')
    server.stdin.flush()
    time.sleep(1)
    with log.open('rb') as written:
        written.seek(before)
        return re.sub('\x1b\\[[0-9;]*m', '', written.read().decode(errors='replace'))


def ready(server, port, folder):
    for _ in range(1200):
        if server.poll() is not None:
            sys.exit('The server ended:\n' + (folder / 'server.log').read_text()[-3000:])
        try:
            return socket.create_connection(('127.0.0.1', port), 5).close()
        except OSError:
            time.sleep(0.25)
    sys.exit('The server did not start in five minutes')


def census(clients, kind):
    """What the clients were shown, by the names of the entity types."""
    if newer := NEWER.get(kind):
        names = json.loads(newer.read_text())['entity_types']
    else:
        types = json.loads((ROOT / 'priv/registry/entity_facts.json').read_text())['types']
        names = {str(entry['id']): name.removeprefix('minecraft:') for name, entry in types.items()}
    clients['sees'] = dict(sorted(((names.get(kind, kind), count) for kind, count in clients['sees'].items()),
                                  key=lambda row: -row[1]))


def pause(pid, seconds):
    """The host gives the server nothing for a while; does it catch up afterwards?"""
    for signalled in (signal.SIGSTOP, signal.SIGCONT):
        for each in family(pid):
            os.kill(each, signalled)
        if signalled == signal.SIGSTOP:
            time.sleep(seconds)


def play(work, kind, target, options):
    folder = pathlib.Path(tempfile.mkdtemp(prefix='swarm-'))
    port, rcon_port = free_ports(2)
    settings = properties(work, port, rcon_port)
    (folder / 'server.properties').write_text(''.join(f'{key}={value}\n' for key, value in settings.items()))
    names = [f'Swarm{index}' for index in range(work['players'])]
    operators = [{'uuid': offline_uuid(name), 'name': name, 'level': 4, 'bypassesPlayerLimit': False} for name in names]
    for place in (folder, folder / 'world'):
        place.mkdir(exist_ok=True)
        if kind == 'valimc' or place == folder:
            (place / 'ops.json').write_text(json.dumps(operators))
    if options.accept_eula:
        (folder / 'eula.txt').write_text('eula=true\n')
    if kind in REWRITES:
        REWRITES[kind](folder, settings)
    elif kind != 'valimc':
        # What a server jar unpacked and patched beside itself, so that a run does not; and
        # Paper lets one address join only once in four seconds unless told otherwise.
        for name in ('cache', 'libraries', 'versions'):
            if (made := pathlib.Path(target).resolve().parent / name).is_dir():
                (folder / name).symlink_to(made)
        (folder / 'bukkit.yml').write_text('settings:\n  connection-throttle: -1\n')
    (folder / 'workload.json').write_text(json.dumps(work))

    server = start(kind, target, folder, options.java.split(), options.cores)
    swarm = None
    try:
        typing = kind in REWRITES
        ready(server, port if typing else rcon_port, folder)
        console = lambda command: typed(server, folder, command) if typing else Rcon(rcon_port).run(command)
        for command in work.get('first_commands', []):
            console(command)
        swarm = subprocess.Popen(
            [TARGET / 'release/swarm', folder / 'workload.json', NEWER.get(kind, PACKETS), f'127.0.0.1:{port}'],
            stdout=(folder / 'clients.json').open('w'), stderr=subprocess.PIPE, text=True)
        samples, at = {}, {}
        for line in swarm.stderr:
            line = line.strip()
            print(f'  {line}', flush=True)
            word = line.split()[0]
            if word == 'over':
                others = since(at['measuring'][3])
            at[word] = (time.time(), used(server.pid), used(swarm.pid), host_seconds())
            if word == 'measuring' and kind == 'valimc' and options.profile:
                console(f"spark profiler start --timeout {work['seconds'] + 30} --interval 10")
            if word == 'measuring' and options.pause:
                threading.Timer(5, pause, (server.pid, options.pause)).start()
            if word == 'over':
                if kind == 'valimc' and options.profile:
                    console('spark profiler stop')
                everything = 'execute if entity @e[type=!player]'
                asks = {'valimc': ['tick query', 'spark tps', 'spark ping', everything], 'folia': ['tps']}
                for command in asks.get(kind, ['tick query', everything]):
                    samples[command] = console(command)
        swarm.wait()
        clients = json.loads((folder / 'clients.json').read_text())
        census(clients, kind)
        begin, end = at['measuring'], at['over']
        wall = end[0] - begin[0]
        ours = sum(end[which][0] - begin[which][0] for which in (1, 2))
        result = {
            'clients': clients,
            'server': {
                'cores_used': round((end[1][0] - begin[1][0]) / wall, 2),
                'cores_used_by_clients': round((end[2][0] - begin[2][0]) / wall, 2),
                # What ran beside the measurement and took its processors.
                'cores_used_by_others': round((others - ours) / wall, 2),
                'memory_mib': round(end[1][1]),
                # Unlike time they do not depend on which cores the server got, or their clock.
                'instructions_per_s_m': round((end[1][2] - begin[1][2]) / wall),
                'said': samples,
            },
            'load_average': os.getloadavg(),
        }
        if options.pause:
            result['paused_s'] = options.pause
        if options.restart == 'crash':
            # What a crash may lose is what the last second did.
            time.sleep(2)
            for each in family(server.pid):
                os.kill(each, signal.SIGKILL)
        else:
            console('stop')
            server.stdin.close()
        try:
            server.wait(timeout=120 if kind not in REWRITES else 20)
        except subprocess.TimeoutExpired:
            print('  still running after its stop')
        result['log_problems'] = problems(folder / 'server.log')
        if options.restart:
            shutil.copy(folder / 'server.log', folder / 'first.log')
            server = start(kind, target, folder, options.java.split(), options.cores)
            result['kept'] = kept(work, folder, port, rcon_port, server, clients['players'])
        return settings, result, folder
    finally:
        for process in (swarm, server):
            if process and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    process.kill()


def kept(work, folder, port, rcon_port, server, before):
    """What the restarted server knows of what each client left."""
    ready(server, rcon_port, folder)
    again = {'name': work['name'], 'players': work['players'], 'view': 2, 'seconds': 15, 'warm_seconds': 2,
             'join_per_second': 100, 'commands': []}
    (folder / 'again.json').write_text(json.dumps(again))
    swarm = subprocess.Popen(
        [TARGET / 'release/swarm', folder / 'again.json', PACKETS, f'127.0.0.1:{port}'],
        stdout=(folder / 'again-clients.json').open('w'), stderr=subprocess.PIPE, text=True)
    inventories = blocks = built = 0
    for line in swarm.stderr:
        if line.startswith('measuring'):
            for index, player in enumerate(before):
                said = Rcon(rcon_port).run(f'data get entity Swarm{index} Inventory')
                held = re.search(r'\{[^{}]*"minecraft:stick"[^{}]*\}', said)
                inventories += bool(held and re.search(rf'count: {index % 64 + 1}\b', held[0]))
                if player['block']:
                    (x, y, z), stands = player['block']
                    built += 1
                    what = 'minecraft:stone' if stands else 'minecraft:air'
                    blocks += 'passed' in Rcon(rcon_port).run(f'execute if block {x} {y} {z} {what}')
    swarm.wait()
    Rcon(rcon_port).run('stop')
    server.wait(timeout=120)
    after = json.loads((folder / 'again-clients.json').read_text())['players']
    apart = sorted(max(abs(a - b) for a, b in zip(one['left'], other['came']))
                   for one, other in zip(before, after) if one['left'] and other['came'])
    return {'players': len(before), 'came_back': len(apart), 'inventories': inventories, 'built': built, 'blocks': blocks,
            'farthest_from_where_it_left': round(apart[-1], 3) if apart else None}


def problems(log):
    lines = [line for line in log.read_text(errors='replace').splitlines()
             if re.search(r'\[(error|warning)\]|/(ERROR|WARN)\]', line)]
    return {'count': len(lines), 'first': [line[:300] for line in lines[:10]]}


def host():
    chip = platform.processor()
    if sys.platform == 'darwin':
        chip = subprocess.run(['sysctl', '-n', 'machdep.cpu.brand_string'], capture_output=True, text=True).stdout.strip()
    return {'platform': platform.platform(), 'cpu': chip, 'cores': os.cpu_count()}


def revision():
    git = lambda *arguments: subprocess.run(['git', *arguments], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    return {'commit': git('rev-parse', 'HEAD'), 'changed_files': len(git('status', '--porcelain').splitlines())}


def file_digest(path):
    path = pathlib.Path(path)
    if path.is_dir():
        path = path / 'releases/start_erl.data'
    return hashlib.sha256(path.read_bytes()).hexdigest()[:16]


def record(work, kind, target, options, attempt=1):
    RESULTS.mkdir(parents=True, exist_ok=True)
    print(f"{kind}: {work['name']}, {work['players']} players", flush=True)
    settings, result, folder = play(work, kind, target, options)
    for profile in (folder / '.local/profiles').glob('*.*'):
        shutil.copy(profile, RESULTS / f"{work['name']}-{work['players']}-{profile.name}")
    if options.keep:
        print(f'  server kept in {folder}')
    else:
        subprocess.run(['rm', '-rf', str(folder)])
    now = datetime.datetime.now(datetime.timezone.utc)
    whole = {
        'at': now.isoformat(timespec='seconds'), 'workload': work, 'settings': settings,
        'target': {'kind': kind, 'path': str(target), 'digest': file_digest(target),
                   'java': None if kind == 'valimc' else options.java, 'cores': options.cores},
        'revision': revision(), 'host': host(), 'result': result,
    }
    others = result['server']['cores_used_by_others']
    if others > options.quiet and attempt < 5:
        print(f'  disturbed: something else used {others} cores; again when it is quiet', flush=True)
        while others > options.quiet:
            before = host_seconds()
            time.sleep(20)
            others = since(before) / 20
        return record(work, kind, target, options, attempt + 1)
    path = RESULTS / f"{now:%Y%m%d-%H%M%S}-{kind}-{work['name']}-{work['players']}.json"
    path.write_text(json.dumps(whole, indent=1) + '\n')
    show(path)
    return whole


def tick_ms(whole):
    """How long the server says its ticks took, or None where it was not asked."""
    said = ' '.join(whole['result']['server']['said'].values())
    found = re.search(r'Average time per tick: ([0-9.]+) ?ms', said)
    return float(found[1]) if found else None


def keeps_up(whole):
    """Whether its clients played on: all of them to the end, twenty ticks a second, and half of
    the answers within a quarter of one. A server may send its clock on time while its world or
    its players' packets fall behind, which its ticks' own time and the answers show."""
    clients = whole['result']['clients']
    if (tick_ms(whole) or 0) > 50:
        return False
    second, answer = clients['twenty_ticks'], clients['answer']
    return (clients['timing']['playing_at_end'] >= whole['workload']['players']
            and bool(second and second.get('count')) and second['p50_ms'] <= 1050
            and not (answer and answer.get('count') and answer['p50_ms'] > 250))


def curve(rows):
    print(f"\n{'':22}{'players':>8}{'twenty ticks':>14}{'tick':>10}{'answer p50/p99':>18}{'cores':>7}{'G instr/s':>11}{'MiB':>7}")
    for whole in rows:
        clients, server = whole['result']['clients'], whole['result']['server']
        answer, second = clients['answer'] or {}, clients['twenty_ticks'] or {}
        print(f"{whole['target']['kind'] + ' ' + whole['workload']['name']:22}{whole['workload']['players']:>8}"
              f"{second.get('p50_ms', 0):>11.0f} ms{tick_ms(whole) or 0:>7.1f} ms{answer.get('p50_ms', 0):>10.0f} / {answer.get('p99_ms', 0):<5.0f}"
              f"{server['cores_used']:>7}{server.get('instructions_per_s_m', 0) / 1000:>11.1f}"
              f"{server['memory_mib']:>7}{'' if keeps_up(whole) else '  behind'}")


def show(path):
    whole = json.loads(pathlib.Path(path).read_text())
    clients, server, work = whole['result']['clients'], whole['result']['server'], whole['workload']
    times = lambda key: (lambda h: f"{h['p50_ms']:.0f} / {h['p99_ms']:.0f} / {h['max_ms']:.0f}" if h and h.get('count') else '–')(clients[key])
    print(f"{path}\n{whole['target']['kind']}: {work['name']}, {work['players']} players, "
          f"{whole['target'].get('cores') or 'all'} cores, "
          f"{clients['timing']['playing_at_end']} at the end")
    for label, key in [('joined', 'joined'), ('view complete', 'view_complete'), ('answer to a block action', 'answer'),
                       ('swing seen by others', 'swing_seen'), ('ping', 'ping'), ('twenty ticks', 'twenty_ticks')]:
        print(f'  {label:26} {times(key)} ms (p50 / p99 / max)')
    print(f"  cores {server['cores_used']} (clients {server['cores_used_by_clients']}, "
          f"others {server.get('cores_used_by_others', '?')}), "
          f"{server.get('instructions_per_s_m', 0) / 1000:.1f} G instructions a second, {server['memory_mib']} MiB, "
          f"{clients['bytes'] / 1e6:.0f} MB received, {clients['corrections']} corrections, {clients['deaths']} deaths, "
          f"{clients['held_share']:.1%} of the time without terrain, {clients['late_client_ticks']} late client ticks")
    if partial := clients.get('partial_views'):
        print(f'  {partial} views never became whole')
    if unplaced := clients.get('unplaced'):
        print(f'  {unplaced} stayed at the spawn: only water where their place would be')
    if sees := clients.get('sees'):
        most = ', '.join(f'{count} {name}' for name, count in list(sees.items())[:8])
        print(f"  shown to them at the end: {sum(sees.values())} entities ({most})")
    for text in server['said'].values():
        print('  | ' + text.strip().replace('\n', '\n  | '))
    if back := whole['result'].get('kept'):
        print(f"  after its restart: {back['came_back']} of {back['players']} came back, at most "
              f"{back['farthest_from_where_it_left']} blocks from where they left, {back['inventories']} with what they held; "
              f"{back['blocks']} of {back['built']} blocks as they were")
    for why, count in clients['ends'].items():
        print(f'  {count} × {why}')
    if whole['result']['log_problems']['count']:
        print(f"  {whole['result']['log_problems']['count']} warnings in the log, first: {whole['result']['log_problems']['first'][0]}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('list')
    shown = commands.add_parser('show')
    shown.add_argument('records', nargs='+')
    run, again = commands.add_parser('run'), commands.add_parser('again')
    run.add_argument('workloads', nargs='+', choices=WORKLOADS)
    run.add_argument('--players', type=int, nargs='+', default=[50])
    run.add_argument('--set', action='append', default=[], metavar='KEY=VALUE', help='change a field of the workload')
    run.add_argument('--places', metavar='RECORD.json', help='put each client where it was in this record')
    run.add_argument('--to-limit', action='store_true',
                     help='no more players on a server once it no longer keeps up (`keeps_up`)')
    again.add_argument('record')
    for each in (run, again):
        each.add_argument('--server', action='append', default=[], metavar='NAME=PATH')
        each.add_argument('--java', default='java -Xms4G -Xmx4G', help='what starts a jar')
        each.add_argument('--cores', type=int, help='tell the server that the host has this many')
        each.add_argument('--accept-eula', action='store_true', help="you accept Minecraft's EULA for these servers")
        each.add_argument('--pause', type=float, metavar='SECONDS',
                          help='freeze the server so long, five seconds into the measurement')
        each.add_argument('--quiet', type=float, default=1.5, metavar='CORES',
                          help='repeat a run during which other programs used more than this')
        each.add_argument('--profile', action='store_true', help="record ValiMC's own profile (docs/profiling.md)")
        each.add_argument('--restart', choices=['stop', 'crash'], help='see what a stop or a crash leaves (it needs RCON)')
        each.add_argument('--keep', action='store_true', help='keep the world and the log')
    options = parser.parse_args()

    if options.command == 'list':
        for name, work in WORKLOADS.items():
            print(f"{name:10} {work['about']}")
        return
    if options.command == 'show':
        for path in options.records:
            show(path)
        return

    subprocess.run(['cargo', 'build', '--release', '--quiet'], cwd=ROOT / 'bench/swarm', check=True,
                   env=os.environ | {'CARGO_TARGET_DIR': str(TARGET)})
    servers = [each.split('=', 1) for each in options.server]
    if options.command == 'again':
        old = json.loads(pathlib.Path(options.record).read_text())
        works = [old['workload']]
        servers = servers or [[old['target']['kind'], old['target']['path']]]
    else:
        changes = {key: json.loads(value) for key, value in (each.split('=', 1) for each in options.set)}
        works = [workload(name, players, changes) for name in options.workloads for players in options.players]
        if options.places:
            # Folia has no `spreadplayers`.
            left = json.loads(pathlib.Path(options.places).read_text())['result']['clients']['players']
            for work in works:
                work['spots'] = [player['left'] for player in left]
                work['commands'] = [SAFE, 'tp @s {x} {y} {z}']
    if not servers:
        parser.error('--server is needed')
    if any(kind == 'folia' for kind, _ in servers) and any('spreadplayers' in each for work in works for each in work['commands']):
        parser.error('Folia has no `spreadplayers` and would leave everyone at the spawn: give it the --places of a record')
    rows, behind = [], set()
    for work in works:
        if options.restart:
            work['commands'] = [*work['commands'], 'item replace entity @s hotbar.4 with minecraft:stick {count}']
        for kind, target in servers:
            if (kind, work['name']) in behind:
                continue
            rows.append(record(work, kind, target, options))
            if options.command == 'run' and options.to_limit and not keeps_up(rows[-1]):
                behind.add((kind, work['name']))
    if len(rows) > 1:
        curve(sorted(rows, key=lambda row: (row['workload']['name'], row['target']['kind'])))


if __name__ == '__main__':
    main()
