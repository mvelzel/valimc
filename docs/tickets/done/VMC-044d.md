# VMC-044d — Illagers and patrols

Status: Done
Milestone: M4
Depends on: [VMC-044c](VMC-044c.md).

Outposts and mansions place pillagers, vindicators and evokers, but with no
kind they stand inert, and no patrol ever spawns. After this ticket the
illagers fight as vanilla's do: vindicators with axes, pillagers with
crossbows, evokers with fangs, vexes and wololo, ravagers with their roar;
patrols find players outside villages, captains carry the ominous banner
and drop ominous bottles, and a totem of undying saves whoever holds it.

Slices:

- [VMC-044d1](VMC-044d1.md) — the raider base (patrol data and goals, the
  captain's banner, illager allies, patrol despawning) with the witch on it,
  and the vindicator.
- [VMC-044d2](VMC-044d2.md) — the pillager and the mob crossbow (charge,
  shot, multishot), its spawn crossbow and loot; outposts come alive.
- [VMC-044d3](VMC-044d3.md) — the evoker: the spellcaster base, fangs and
  wololo, the fang entity and its loot.
- [VMC-044d4](VMC-044d4.md) — vexes: no-physics flight, their goals,
  limited life, and the evoker's summon.
- [VMC-044d5](VMC-044d5.md) — the ravager: its attack, stun and roar,
  leaf breaking, and a shield's stun.
- [VMC-044d6](VMC-044d6.md) — patrols (`PatrolSpawner`), the ominous
  bottle and the totem of undying.

Acceptance (the backlog row): pillagers, vindicators, evokers with vexes
and fangs, ravagers and the totem; outposts and patrols; ominous bottles,
matching the oracle.

Out of scope (VMC-044e): raids, raid buffs, banner pickup, ravager riders,
door breaking, moving through the village and celebrating (their goals stay
idle), and Bad Omen turning into Raid Omen. The illusioner (no natural
spawn) is left out.

## Research findings (October 31, 2026)

What the slices reuse and what they lack, from 26.3 and the current code:

- **Mob crossbow (044d2):** the piglin's `CrossbowAttack` behaviour is inert
  (`mobs/brains/piglin.rs`); the player's crossbow lives in
  `lib/valimc/player/projectiles.ex`, the mob arrow in
  `RegionData.mob_shoot`. Port `RangedCrossbowAttackGoal` after
  `ranged_bow_attack.rs`: path delay `UniformInt(20, 40)` on the mob random,
  the charge (`getChargeDuration`, sounds at 20% and 50%, the loaded sound's
  pitch on the level random), `attackDelay = 20 + nextInt(20)`, then
  `performCrossbowAttack` (power 1.6, spread `14 - 4 * difficulty`,
  `getProjectileShotVector`, pitch draws only past the first projectile).
  The pillager's finalize equips and enchants first (`nextInt(300)` for
  `pillager_spawn_crossbow`), then a raider's draws. Its loot needs the
  `raider` entity predicate (captain, no raid: an ominous bottle).
- **Evoker (044d3):** spellcaster base (`SpellTicks`, the spell byte),
  fangs (16 in a line, or rings of 5 and 8 within 3 blocks; a non-mob
  entity after the area effect cloud's pattern, 6 magic damage past owner
  and allies, event 4, gone after 22 ticks), wololo (a blue sheep within 16
  turns red while mobs may grief), loot (totem, emerald).
- **Vex (044d4):** the motion kernel has no `noPhysics` mob flag; needed
  with `VexMoveControl`, the charge, random-move and copy-owner goals,
  limited life (starve damage), saved owner, bound position and life. The
  summon draws `nextInt(8) + 1`, three positions and lives, finalized on the
  level random.
- **Ravager (044d5):** attack, stun and roar ticks; leaves broken while mobs
  may grief; the roar (6 damage within 4, strong knockback, event 69). A
  shield block (`nextDouble() < 0.5`: stun 40 ticks, else knockback) draws
  on the ravager's random while the block is resolved in the player's
  owner (`player/hurt.ex`): the slice must define that hand-over.
- **Patrols, bottle, totem (044d6):** no patrol spawner yet (vanilla runs
  it after phantoms and before cats; `spawn_patrols` game rule missing;
  `EARLY_GAME` timeline false before clock tick 120000; none in mushroom
  fields; group size `ceil(local difficulty) + 1`). Drinking an ominous
  bottle is unsupported (`item_use.ex`). Death protection has a component
  schema only; neither player nor mob death reads it.
- **Oracles:** `IllagerOracle` (stage `illagers`) for scenes,
  `HostileOracle.ILLAGERS` for spawn cases, `EntityOracle` for the new
  synced fields, `LootOracle.ENTITY_TABLES` for the tables, CombatOracle for
  totem and shield cases, and an `IllagerOracle patrols` mode for the
  spawner's draws.
- **Known gap seen in 044d1:** a mob without AI keeps no push or knockback
  motion (vanilla pushes such a pair twice a tick).

## State (December 11, 2026)

044d1–044d6 are on main.

Seen on the client in M4's runs; [VMC-084](VMC-084.md#client-runs-item-1) says what was not.
