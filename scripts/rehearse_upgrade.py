#!/usr/bin/env python3
"""Carry a world from an older Minecraft through ValiMC to the next one (VMC-055d).

    python3 scripts/rehearse_upgrade.py --older OLD.jar --next NEXT.jar --java JAVA --accept-eula

1. The older server makes a world and puts known things in it.
2. It comes to ValiMC: directly when its data version is one `Storage.DataFix` upgrades, and
   through this release's vanilla server with `--forceUpgrade`, as any older one must.
3. ValiMC plays each for a moment, changes something, and exports it.
4. The next version opens the export with `--forceUpgrade`.

At each step the same questions are asked over RCON, and every answer must be the one the
older server gave. Folders go in `.local/upgrade/rehearsal`; the jars are Mojang's own.
"""
import argparse, json, os, pathlib, re, shutil, subprocess, sys, time, zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'bench'))
from swarm import Rcon, free_ports, ready  # noqa: E402
from pinned import DATA_VERSION, SERVER_JAR, VERSION  # noqa: E402
from heavy import main_checkout  # noqa: E402

PLACE = ROOT / '.local/upgrade/rehearsal'
AT = '8 120 8'

# What the older server puts into its world; names and syntax all these versions know.
MAKE = [
    'forceload add 0 0 47 47',
    'fill 4 119 4 12 119 12 stone',
    f'setblock {AT} chest[facing=west]{{Items:[{{Slot:0b,id:"minecraft:diamond_sword",count:1,components:'
    '{"minecraft:enchantments":{"minecraft:sharpness":5},"minecraft:custom_name":"Old blade"}},'
    '{Slot:5b,id:"minecraft:bread",count:17}]}',
    'setblock 9 120 8 oak_sign[rotation=4]{front_text:{messages:["first","second","",""]}}',
    'setblock 10 120 8 decorated_pot{sherds:["minecraft:angler_pottery_sherd","minecraft:brick",'
    '"minecraft:arms_up_pottery_sherd","minecraft:brick"]}',
    'setblock 6 120 6 repeater[delay=3,facing=north]',
    'setblock 11 120 8 furnace[facing=south]{Items:[{Slot:1b,id:"minecraft:coal",count:9}]}',
    'summon villager 5.5 120 10.5 {CustomName:"Elder",PersistenceRequired:1b,NoAI:1b,'
    'VillagerData:{type:"minecraft:plains",profession:"minecraft:farmer",level:3}}',
    'summon horse 10.5 120 5.5 {CustomName:"Mare",Tame:1b,NoAI:1b,PersistenceRequired:1b}',
    'scoreboard objectives add coins dummy',
    'scoreboard players set Alice coins 41',
    'team add red',
    'data modify storage kept:all list set value [1,2,3]',
    'worldborder set 6000',
    'time set 6000',
    'bossbar add kept:bar "Bar"',
    'bossbar set kept:bar value 12',
]

# Asked at every step. A question whose words changed between versions compares numbers and names.
ASK = [
    'execute if block 8 120 8 chest[facing=west]',
    'execute if block 9 120 8 oak_sign[rotation=4]',
    'execute if block 10 120 8 decorated_pot',
    'execute if block 6 120 6 repeater[delay=3,facing=north]',
    'execute if block 4 119 4 stone',
    'data get block 8 120 8 Items[0].id',
    'data get block 8 120 8 Items[0].components."minecraft:enchantments"."minecraft:sharpness"',
    'data get block 8 120 8 Items[0].components."minecraft:custom_name"',
    'data get block 8 120 8 Items[1].count',
    'data get block 9 120 8 front_text.messages[1]',
    'data get block 11 120 8 Items[0].count',
    'data get entity @e[type=villager,name=Elder,limit=1] VillagerData.level',
    'data get entity @e[type=horse,name=Mare,limit=1] Tame',
    'scoreboard players get Alice coins',
    'data get storage kept:all list',
    'worldborder get',
    'team list red',
    'bossbar get kept:bar value',
]
# The four sides of the pot moved to other names in 26.3.
POT = 'data get block 10 120 8 sherds'
MARK = 'setblock 7 120 7 gold_block'


def settings(folder, level):
    port, rcon = free_ports(2)
    (folder / 'server.properties').write_text(
        f'server-ip=127.0.0.1\nserver-port={port}\nonline-mode=false\nenable-rcon=true\nrcon.port={rcon}\n'
        f'rcon.password=swarm\nlevel-name={level}\nlevel-seed=20261225\npause-when-empty-seconds=0\n')
    return rcon


def session(command, folder, rcon, environment, work):
    with (folder / 'server.log').open('a') as log:
        server = subprocess.Popen(command, cwd=folder, env=environment, stdin=subprocess.DEVNULL, stdout=log,
                                  stderr=subprocess.STDOUT)
    try:
        ready(server, rcon, folder)
        answer = work(lambda line: Rcon(rcon).run(line))
        Rcon(rcon).run('stop')
        server.wait(timeout=180)
        return answer
    finally:
        if server.poll() is None:
            server.terminate()
            server.wait(timeout=60)


def vanilla(jar, folder, options, work, *arguments):
    folder.mkdir(parents=True, exist_ok=True)
    (folder / 'eula.txt').write_text('eula=true\n')
    rcon = settings(folder, 'world')
    return session([options.java, '-Xmx3G', '-jar', str(jar), 'nogui', *arguments], folder, rcon, os.environ, work)


def valimc(folder, world, work):
    folder.mkdir(parents=True, exist_ok=True)
    rcon = settings(folder, 'world')
    environment = os.environ | {'MIX_ENV': 'dev', 'VALIMC_PROPERTIES': str(folder / 'server.properties'),
                                'VALIMC_WORLD': str(world), 'VALIMC_CONSOLE': 'false'}
    command = ['sh', '-c', f'cd {ROOT} && exec mix run --no-halt']
    return session(command, folder, rcon, environment, work)


def mix(*arguments):
    done = subprocess.run(['mix', *map(str, arguments)], cwd=ROOT, env=os.environ | {'MIX_ENV': 'dev'},
                          capture_output=True, text=True)
    return done.returncode, (done.stdout + done.stderr).strip()


def ask(run):
    for _ in range(120):
        if 'not loaded' not in run(ASK[0]):
            break
        time.sleep(0.5)
    return {question: tidy(run(question)) for question in [*ASK, POT]}


def tidy(answer):
    """An answer without what may differ: colours, and the names of the block or entity asked."""
    answer = answer.strip()
    if ' has the following ' in answer:
        answer = answer.split(': ', 1)[-1]
    return answer.replace('minecraft:', '')


def make(run):
    for command in MAKE:
        print('   ', run(command)[:110])
    # Mobs answer from the next tick on.
    time.sleep(1)
    return ask(run)


def compare(step, expected, got):
    wrong = 0
    for question, answer in expected.items():
        same = got[question] == answer
        if question == POT:
            same = re.findall(r'\w+_sherd', got[question]) == re.findall(r'\w+_sherd', answer)
        if not same:
            wrong += 1
            print(f'  DIFFERS {question}\n    was {answer}\n    is  {got[question]}')
    print(f"{'FAIL' if wrong else 'PASS'} {step}: {len(expected) - wrong} of {len(expected)} answers are the same")
    return wrong


def facts(jar):
    with zipfile.ZipFile(jar) as archive:
        return json.loads(archive.read('version.json'))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--older', type=pathlib.Path, required=True)
    parser.add_argument('--next', type=pathlib.Path, required=True)
    parser.add_argument('--java', default='java')
    parser.add_argument('--accept-eula', action='store_true', required=True, help="you accept Minecraft's EULA")
    options = parser.parse_args()
    old, new = facts(options.older.resolve()), facts(options.next.resolve())
    place = PLACE / old['id']
    shutil.rmtree(place, ignore_errors=True)
    wrong = 0

    print(f"{old['id']} (data {old['world_version']}) makes a world")
    expected = vanilla(options.older.resolve(), place / 'old', options, make)
    for question, answer in expected.items():
        print(f'  {question}\n    {answer}')

    ways = {'upgraded': place / 'upgraded/world', 'direct': place / 'old/world'}
    shutil.copytree(place / 'old/world', ways['upgraded'])
    this = next(jar for jar in (SERVER_JAR, main_checkout() / f'research/server-{VERSION}.jar') if jar.exists())
    print(f'vanilla {VERSION} upgrades it')
    wrong += compare(f'vanilla {VERSION}', expected, vanilla(this, place / 'upgraded', options, ask, '--forceUpgrade'))

    for way, source in ways.items():
        code, said = mix('valimc.import', source, place / way / 'valimc')
        if way == 'direct' and old['world_version'] < 4899:
            refused = code != 0 or 'older_data_version' in said
            print(f"{'PASS' if refused else 'FAIL'} direct import refused: {said.splitlines()[-1][:200]}")
            wrong += not refused
            continue
        if code or 'left aside' in said:
            sys.exit(f'import {way} failed:\n{said[-3000:]}')
        got = valimc(place / way / 'server', place / way / 'valimc', lambda run: (ask(run), run(MARK))[0])
        wrong += compare(f'ValiMC, {way}', expected, got)
        carried = place / way / 'next'
        carried.mkdir()
        code, said = mix('valimc.export', place / way / 'valimc', carried / 'world')
        if code:
            sys.exit(f'export {way} failed:\n{said[-3000:]}')
        expected_next = expected | {'execute if block 7 120 7 gold_block': 'Test passed'}
        got = vanilla(options.next.resolve(), carried, options,
                      lambda run: ask(run) | {q: tidy(run(q)) for q in expected_next if q not in expected}, '--forceUpgrade')
        wrong += compare(f"{new['id']} (data {new['world_version']}), from ValiMC, {way}", expected_next, got)

    print(f'{wrong} differences; ValiMC is data {DATA_VERSION}')
    sys.exit(bool(wrong))


if __name__ == '__main__':
    main()
