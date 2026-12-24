# VMC-045b2a — The wither's fight

Status: Done
Milestone: M5 bosses ([VMC-096](../VMC-096.md))
Depends on: [VMC-043h](VMC-043h.md) (flying mobs), [VMC-043d](VMC-043d.md) (fireballs).

A wither is a plain mob that does nothing. It becomes the boss that charges up, explodes,
hunts everything alive and breaks what stands in its way.

## Scope

- **Charging**: a fresh wither is invulnerable for 220 ticks, heals from a third of its
  health, and ends in an explosion of power 7 that the whole world hears.
- **Flight**: it hangs over its target, five blocks up while above half health, level with
  it below.
- **Heads**: the main head shoots its target every two seconds; each side head picks its
  own among the living near it, and shoots blue skulls at nothing when left idle on normal
  and hard.
- **Skulls**: 8 damage and an explosion of power 1; the wither effect for 10 or 40
  seconds; the blue ones are slow and break nearly anything. A kill heals the wither.
- **Blocks**: a second after a hurt it breaks the blocks around it, but what is
  `#wither_immune`.
- **Defence**: undead leave it alone and cannot hurt it; below half health arrows and wind
  charges do nothing; no effect takes; nothing catches or carries it.
- **Boss bar**: purple, darkens the sky, seen by whoever tracks the wither, with its name.
- It drops a nether star that lies twice as long. Its charge is saved, exported and
  imported.

Acceptance: vanilla's wither, ticking whole, does the same every tick; a player who comes
or goes gets or loses the bar; a restart mid-charge or mid-fight goes on; a world without
withers pays nothing.

Reference: `WitherBoss`, `WitherSkull`, `ServerBossEvent` of 26.3.

## Decisions

- A bar belongs to the wither's body: each watcher's session shows it on the first sight
  of the mob and takes it away with it, so no process keeps a list of viewers.
- What a wither broke this tick counts as gone in its own move of that tick, through the
  same overlay doors use, and lies in the world after the section's turn.
- A blast knows the mob behind it, so a player it kills died by that mob, a creeper's
  blast included, and a skull's kill heals the wither.
- A projectile's hit on a player goes out before its blast, as in vanilla. This holds for
  a ghast's fireball too.
- A dying squid, fish or wither still turns its body, as vanilla does for mobs that think
  until the end.

## Differences from vanilla

- The bar is sent whole again when the wither changes owner, and its name shows no hover
  text.
- Its heads look for targets among its own section and the players near, as every mob here
  senses. A blast and a skull reach across the border.
- As in vanilla, a side head aims from the head after its own; this is not a bug here.

## Checks

The `wither` stage plays 17 scenes and compares every tick with vanilla: charging,
wandering, easy to hard, a herd, friends it leaves alone, players near, far
and out of sight, breaking blocks with and without mob griefing, both sides of half health,
death, cobwebs and water. `projectiles` flies both kinds of skull through four aims and
three scenes, `explosion` breaks with a blue skull wherever it breaks without.

In a region: the charge survives a restart and its blast crosses the border; a struck
wither empties the chest and hive it breaks; skulls wither, heal and keep their colour;
arrows bounce off below half health; the star lies twice as long. Over a connection: the
bar comes, follows its health and goes; a skull withers a player, and one that kills heals
the wither.

For the client: `/summon wither` and see the bar, the dark sky and the three heads; hit it
beside a wall and see it break out; get it below half health, see its armour and shoot an
arrow at it; walk out of sight and back; die to a skull and read the message; restart the
server during the fight; kill it and take the star. `/summon wither ~ ~ ~ {Invul:220}` shows
the charge and its blast.

Client run 6, December 24, 2026: the wither charged blue and growing with its bar filling, blew its crater, turned three heads, broke walls, bore its shell below half health and let an arrow drop off it. A skull's death message was right, the fight and both bars went on after a restart, and it died in its burst and left a glinting star.
