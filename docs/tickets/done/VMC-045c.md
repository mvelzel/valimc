# VMC-045c — The warden

Status: Done
Milestone: M5 world and bosses ([VMC-096](../VMC-096.md))
Depends on: [VMC-051e](VMC-051e.md) (game events, vibrations and shriekers),
[VMC-081d](VMC-081d.md) (the brain families).

A shrieker's fourth warning played a sound and nothing came. Now the warden does,
and its spawn egg gives the real one.

## What it does

- **It comes** out of the ground within five blocks sideways and six up or down of the
  shrieker, on a full block with room and no fluid. Where none fits, the warning's reply
  plays as before. Darkness falls either way.
- **It thinks** by vanilla's brain: emerging, sniffing, roaring at what angers it,
  walking to a disturbance, fighting, and digging away after a minute without one.
- **It is angry** at each suspect apart: vibrations, projectiles, bumps, sniffs and hits
  raise that by vanilla's amounts, and it runs down once a second. The heart beats by it.
- **It fights** with a blow of 30 that puts a shield away for five seconds, and with a
  sonic boom through blocks, armour and shields at whom it cannot reach. Survival and
  adventure players within twenty blocks are in darkness.
- **In the ground** nothing but the void and `/kill` hurts it, nothing pushes it, and
  explosions pass it.
- It never rides or despawns, is gone in peaceful, and drops a sculk catalyst.
- Its anger, its memories and a vibration on its way outlive a save, a crash and a move
  between owners. `anger` is in its entity data as in vanilla's.

## Decisions

- The section hears for it (`World.Section.Hearing`): before its mobs tick, each warden
  says where it is, picks from what it heard since, and what arrived goes into the native
  tick. A section without a warden asks its store once whether it has one.
- A listener that moves may now lapse by itself (`GameEvents.listen/4`), so one that
  died, left or is no longer simulated is forgotten.
- What is on its way to it is written only as it sets out or arrives, not every tick.
- Its suspects are family data, so anger is saved with it; what hurt it waits for its next
  tick, where its brain has a level to look in.
- Steps now sound from the block that holds a mob up, not the one under its middle, so a
  mob on an edge is heard. This holds for every mob.
- Shulkers and copper golems do not despawn by distance either; that was wrong too.

## Checks

The `warden` stage plays 13 scenes and compares every tick's place, look, brain, randoms,
sounds, pose, anger, suspects and cooldowns with vanilla's own classes: emerging and being
hit then, digging away, sniffing near and far, vibrations, projectiles, a fight, a boom and
its push, being bumped, a mob, a mob and a player, water, and walls and steps.

Over a connection: the fourth warning brings one that tells the client to play its
emerging, a boom at a walled-in player, a shield put away. In a region: one vibration at a
time and the pause after it, anger and a vibration that outlive a restart, no listener
without a warden, `anger` in its entity data.

For the client:

1. In survival, not peaceful, set off a shrieker with `can_summon=true` four times, ten
   seconds apart: the warden digs itself out, with its sounds, and it is dark.
2. Sneak away, then walk: its tendrils flicker, it comes to where you were. Throw a
   snowball: it goes where that lands, and at a second one comes for you.
3. Let it roar and fight. Block with a shield: it is put away. Climb a pillar: it booms.
4. Leave it alone for a minute: it digs away.
5. Kill one (commands help): a sculk catalyst and five experience.
6. Use its spawn egg, and one in peaceful, where it is gone at once.

## Left

Known deviations:

- What it hears is judged (wool between, whether it may be angry at who made it) at its
  next tick, not as it happens.
- A suspect in another section keeps its anger, but the warden cannot see it there, as no
  mob does. That anger still runs down.
- A blow that a mob gives it while it is still red from the last one does not anger it.
- A vehicle that bumps it does not anger it.
- What it is hearing is saved with it, but is not in its exported entity data (`listener`).

In the client (M5 runs 3 and 4, 24 December), seen: it heard a hit, came, struck and threw the
player, boomed at them on a pillar, and darkness pulsed. One summoned with data digs away at once,
as in vanilla.
