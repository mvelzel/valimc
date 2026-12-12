# VMC-044e — Raids

Status: Awaiting client
Milestone: M4
Depends on: [VMC-044d](VMC-044d.md).

After 044d the illagers fight and patrols bring captains, but Bad Omen does
nothing in a village, the raiders' raid goals stay idle and a bell only
marks a meeting point. After this ticket a player who carries Bad Omen into
a village starts a raid: waves by difficulty under a red boss bar, raiders
that march on the village, break doors, pick up a fallen captain's banner
and ride ravagers, villagers that ring the bell, hide and celebrate, and a
victory that makes the player Hero of the Village. A raid survives a
restart and a group handoff, and starts even when its omen crosses group
lines. It is the raid of the M4 gate ([VMC-084](VMC-084.md)).

Slices, in order:

- [VMC-044e1](VMC-044e1.md) (awaiting client) — the raid: its record, tick and waves by
  difficulty, the boss bar and horn, raiders joining and leaving, victory
  with Hero of the Village, durable with its section through restarts and
  transfers.
- [VMC-044e2](VMC-044e2.md) (awaiting client) — omens: Bad Omen into Raid Omen into a raid
  or a stronger one, and the raid's effects across group lines (the omen
  delivered by intent and receipt, heroes' grants, bars elsewhere).
- [VMC-044e3](VMC-044e3.md) (awaiting client) — raiders in a raid: marching to the village,
  recruiting, moving through it, banner pickup, celebrating, doors opened
  and broken, witches healing raiders.
- [VMC-044e4](VMC-044e4.md) (awaiting client) — ravager riders: mob passengers (one mob
  riding another) and the raid's riders.
- [VMC-044e5](VMC-044e5.md) (awaiting client) — the bell: ringing it, its resonance and the
  raiders' glow, villagers hiding.
- [VMC-044e6](VMC-044e6.md) (awaiting client) — villagers in a raid: the pre-raid and raid
  activities, the celebration's fireworks and the hero's gifts.
- [VMC-044e7](VMC-044e7.md) (awaiting client) — a whole raid end to end: won, restarted and
  handed over mid-wave, and the raid tick budget in the group bench.

Acceptance (the backlog row): Bad Omen into a raid, waves by difficulty,
the bell, Hero of the Village and a raid across group lines, durable
through restarts; every slice's oracle stage passes, and 044e7's bench
holds the gate's 50 ms p99.

Out of scope: stats and advancements (`raid_trigger`, `raid_win`, the
`voluntary_exile` and `hero_of_the_village` triggers) wait for their own
tickets; players riding anything stays VMC-046's, which builds on 044e4's
mob passengers; the illusioner still has no natural spawn and no raid wave.

## Research findings (December 11, 2026)

Vanilla 26.3 (`net.minecraft.world.entity.raid` and the classes below, from
the pinned jar's decompiled source):

- **Raids** (`Raids`, a level's saved data `raids`): raids by an int id
  (`next_id`, `tick`), ticked once per level tick after the block and fluid
  ticks and before the chunk source (spawning, random ticks), block events
  and entities. A raid stops when the `raids` rule is off. `getRaidAt(pos)`
  is the nearest *active* raid whose centre is within 96 blocks
  (`distSqr < 9216`). `canJoinRaid`: alive, may join raids and idle at most
  2400 ticks.
- **Starting** (`createOrExtendRaid(player, pos)`): never for a spectator,
  with the rule off or where the dimension's `can_start_raid` attribute is
  false. The centre is `BlockPos.containing` of the mean of the occupied
  village POIs within 64 of `pos` (summed in POI order, then scaled by
  `1.0 / count`), else `pos`. The raid there (`getRaidAt`) or a new one;
  an unstarted raid not yet listed gets an id. While it has not started or
  its omen level is below 5, it absorbs the player's Raid Omen: level +=
  amplifier + 1, clamped to 0..5.
- **Omens:** Bad Omen ticks every tick: on a player (not a spectator, not
  on peaceful) standing in a village (`sectionsToVillage` of its 16-block
  section at most 1) where no raid is, or the raid's level is below 5, it
  gives Raid Omen for 600 ticks at its amplifier, stores the player's
  `raid_omen_position` (saved) and ends. Raid Omen acts on its last tick
  (remaining 1): `createOrExtendRaid` at that position in the player's
  *current* level, then the position clears and the effect ends.
- **A raid** (`Raid`, saved: `started`, `active`, `ticks_active`,
  `raid_omen_level`, `groups_spawned`, `cooldown_ticks`, `post_raid_ticks`,
  `total_health`, `group_count`, `status`, `center`,
  `heroes_of_the_village`): waves by difficulty (easy 3, normal 5, hard 7),
  a bonus wave when its omen level is above 1, 300 ticks before each wave,
  stopped after 48000 active ticks or on peaceful, active while its centre's
  chunk is loaded, its centre moved to the nearest village section within
  two sections when it is no longer in one, lost when none is after a wave
  spawned, won 40 ticks after the last raider of the last wave, then 600
  ticks of celebration before it stops. Its random is `RandomSource.create()`
  (unseeded), and the boss bar's UUID is drawn from it at construction.
  Celebration ticks and the cached wave position are not saved.
- **Waves:** per type a default count by wave (vindicator 0,0,2,0,1,4,2,5;
  evoker 0,0,0,0,0,1,1,2; pillager 0,4,3,3,4,4,4,2; witch 0,0,0,0,3,0,0,1;
  ravager 0,0,0,1,0,1,0,2; the bonus wave takes the last wave's) plus bonus
  spawns on the raid's random by difficulty. The first raider that can lead
  is the wave's captain with the ominous banner (drop chance 2.0). Each
  joins at the spawn position `(x + 0.5, y + 1, z + 0.5)`, finalised with
  reason `EVENT` at the local difficulty there, then `applyRaidBuffs`
  (pillagers and vindicators enchant their weapon with odds by omen level:
  2 → 0.1, 3 → 0.25, 4 → 0.5, 5 → 0.75). A ravager in wave 5 carries a
  pillager; from wave 7 the first ravager an evoker, the next vindicators.
- **Spawn position** (`findRandomSpawnPos`): `howFar = 0.22 · seconds left
  − 0.24`, a start angle and per try a step of π/8 around the centre at
  `32 · howFar` plus `nextInt(3) · floor(howFar)`; the `WORLD_SURFACE`
  height within 96 of the centre's; not in a village unless at most 7
  seconds are left; chunks loaded 10 blocks round, entity-ticking, and the
  ravager's spawn placement (or snow below and air). A cached position is
  sought every fifth cooldown tick (8 tries) and at a wave (20 tries); six
  failed waves in one tick stop the raid.
- **Members:** the raid keeps each wave's raiders and captain (rebuilt from
  the raiders' saved `RaidId` when they load). Every 20 ticks it drops
  raiders removed, in another dimension or 112 blocks off (`distSqr ≥
  12544`), and, past 600 ticks of age, those no longer in the level or 30
  times idle outside a village. A raider killed by a player names a hero;
  a hurt raider updates the bar. A raider in a raid never despawns. A
  raider that may join raids joins the raid where it stands every 20 game
  ticks; one hunting a player or golem resets its idle time.
- **Bar and horn:** red, ten notches; `event.minecraft.raid`, with
  " - Raiders Remaining: N" at two or fewer, the victory and defeat titles
  after; progress is the living raiders' health over the wave's total, or
  the cooldown's share. Its players (every 20 ticks) are the living players
  whose `getRaidAt` is this raid. The horn (`event.raid.horn`, volume 64,
  one seed) goes to players within 64 blocks horizontally of the spawn or
  in the bar, placed 13 blocks from each toward it.
- **Hero of the Village:** at victory each hero still in the level gets it
  for 48000 ticks at amplifier `omen level − 1`, not ambient, no particles,
  with its icon. Villagers discount a hero's trades (already in 044b) and
  throw gifts from their profession's gift table (`GiveGiftToHero`).
- **Raider goals** (`Raider`): `ObtainRaidLeaderBannerGoal` (an ominous
  banner item within follow range while the wave has no living captain;
  a reachable path, unreachable ones cached 600 ticks), `PathfindToRaidGoal`
  (outside the village toward the centre, recruiting raiders within 16
  every 20 ticks), `RaiderMoveThroughVillageGoal` (a random `home` POI
  within 48, the last three visited skipped), `RaiderCelebration` (after a
  loss: the synced celebrating flag, its sound and jumps), the illagers'
  `RaiderOpenDoorGoal`, the vindicator's door breaking on normal and hard,
  and the witch healing raiders (`NearestHealableRaiderTargetGoal` and the
  player target's cooldown).
- **Riders:** a raider riding a ravager does not control it
  (`Ravager.updateControlFlags`); the passenger sits at the vehicle's
  attachment, ticks after it and reaches with the vehicle's box.
- **Bell** (`BellBlockEntity`): a ring (block event 1 with the face) marks
  living entities within 32 with `heard_bell_time`; after 5 ticks raiders
  within 32 make it resonate; 40 ticks later raiders within 48 glow for 60.
  Villagers that hear it with no raid there hide (`HIDE`).
- **Villagers** (`VillagerGoalPackages`): `SetRaidStatus` and
  `ResetRaidStatus` move a villager between `PRE_RAID` (ring the bell, walk
  to the meeting point), `RAID` (sky-seeing spots, hiding places, and after
  victory `CelebrateVillagersSurvivedRaid`: sounds and firework rockets)
  and its schedule; a villager in an active raid sends event 42 now and
  then.

What ValiMC has: the raider data and goals of 044d1 (raid fields saved,
raid goals idle, `raider/has_raid` always false), POIs and
`sectionsToVillage` in Rust (`mobs::ai::pois`) and Elixir
(`World.Pois`), villager brains with `SetRaidStatus` drawing but inert and
`HeardBell` and `GiveGiftToHero` inert, the hero discount in trading, a
boss-bar protocol (`Protocol.BossPackets`) and the dragon fight's bar and
section-held record (`World.Dragon.Arena`), status effects with Glowing, the
loot evaluator (without the gift tables), `Txn.Permits` and `Txn.Receipts`, the
durable entity handoff, and the group transfer. It lacks raids, mob
passengers, a firework rocket entity, door breaking, bells that ring, the
`raids` game rule and the `can_start_raid` dimension attribute.

## Design

### Where a raid lives

A raid belongs to the section that holds its centre, and so to that
section's group. Its record is a part of the section's owner state
(`RegionData`'s `raids`, by id), as the dragon fight's is, so it moves with
the section wherever the section goes and is saved in that section's frames
and checkpoints. The group's raid call takes the records and returns them
after the tick. The group's `MobWorld` keeps each raid's index entry (id,
centre, activity, waves, omen level), so `getRaidAt`, `isVillage` and a
raider's `getCurrentRaid` are reads inside the group's own resources, and
every change to a raid happens in the group process that owns all of them,
one call at a time.

(Corrected in 044e1: the design first put the record in a cell of the
native `MobSection`. The raid's effects (spawns, bar, horn, heroes) are the
owner's, its storage is a compared part with counters that wait for a
checkpoint, which `RegionStorage` already does for parts, and a native
section's journal saves only mobs. A few raids a group pass the boundary
cheaply as terms.)

Everything a raid touches is in that group. A raid reaches 112 blocks (7
chunks) from its centre (members, bar players, spawn positions, the POIs it
averages), and the regionizer puts every loaded section within three
sections (24 chunks) of another in one group, so whatever is loaded in a
raid's reach is in its group at every tick boundary. A transfer moves
whole groups or pieces at least three sections apart, so the raid and its
reach move in one message. 044e1 asserts this invariant in tests.

A raid's id is a UUID made by the owner that creates it, not drawn from any
game random. Raiders save it as their raid. Its random is a legacy random
seeded from the id's first 64 bits and saved with it, so a restarted raid
draws on; vanilla's is unseeded and not saved, so any seed is vanilla's
behaviour. The bar's UUID is derived from the raid id, so a raid that
moves keeps its bar on every client.

### The raid tick

Each group runs its raids once a tick in one call over its `MobWorld`
(`valimc_core::mobs::raids`), after the native world takes the tick's level
and before natural spawning and the sections' phases, raids in id order.
Vanilla runs raids after block and fluid ticks and before random ticks; a
ValiMC group runs natural spawning before its sections' block phases, so
the raid goes before both (corrected in 044e1: "after the block phase"
would split every section's phases). A raid reads nothing a block tick
changes that tick except a block at a wave's spawn position, one tick
late. The call returns what leaves the resources: the mobs a wave spawns,
with their sections (adopted as natural spawning's are), boss-bar
operations per player, horn sounds, Hero of the Village grants and the
records after the tick. Raiders read their raid through the `MobWorld`
index during their turns; what they change (a join, an arrival) is noted
in their section and applied by the next raid tick, and a death or hurt is
seen there from the raider's state (corrected in 044e1: a raid is not
changed from inside another section's turn).

Membership is a raider's saved raid id. The raid keeps its members (uuid,
wave, captain) as a table rebuilt from the group's raiders: a raider
adopted with a raid id joins without adding to the total health, as
vanilla's `addWaveMob(updateHealth = false)`. A raider whose section
leaves the group reads as removed and leaves at the next 20-tick update,
as an unloaded raider leaves vanilla's raid; it keeps its raid id and
rejoins when its section returns. A raid id that names no raid in the group
reads as no raid and is kept, so a raider loaded before its raid's section
links when that section arrives; a raider changing dimension drops it.

### Across group lines

Inside a group every raid effect is a plain call, durable in the group's
one frame with the player and sections it touches. Three effects can leave
the group, and each uses an existing primitive:

- **The omen** (044e2). Raid Omen acts at a position the player may have
  left: across a portal (vanilla starts the raid at that position in the
  player's current dimension), by pearl or by `/tp`. When that position's
  section is in another group or not loaded, the player's owner ends the
  effect and writes an outgoing omen intent (sequence, dimension,
  position, amplifier, spectator flag) into the player's frame; it is
  delivered by the section's route like an entity handoff, a section not
  loaded being admitted first with a timed `raid_omen` loading ticket. The
  receiving group applies `createOrExtendRaid` and records a receipt in
  the section's omen receipt table (`Txn.Receipts`, source the player's
  uuid) in the same frame; the player's owner clears the intent on the
  durable receipt. A replayed intent is a duplicate, so a raid's omen level
  rises exactly once.
- **Heroes** (044e2). At victory the raid grants Hero of the Village to its
  heroes in its dimension: inline for those its group hosts, by message
  to the hosting group for the others, sent once the victory frame is
  durable. Granting the same effect twice is a refresh, so the grant needs
  no receipt; a hero offline or in another dimension gets nothing, as in
  vanilla.
- **Bars.** A raid sends its bar's operations to each player by uuid
  through the player's connection, so a player who left the group (or the
  raid's section left the group) still gets the removal. The set of
  players shown travels with the raid record in a transfer; it is not
  saved, and a restart's reconnect starts the client without bars.

No raid effect takes a permit: nothing is locked across owners, and the
only conserved quantity (omen levels) goes by intent and receipt.

### Persistence

A raid's record is its centre section's `raids` part, cut in the section's
frame when its state changes (start, wave, status, omen level, heroes,
centre, activity) and with its counters (`ticks_active`, cooldown,
post-raid ticks, total health) by checkpoint, as vanilla's autosave and
ValiMC's other counters do; a counter reaching zero goes at once. A raid
whose centre moves into another section of the group leaves one part and
enters the other in the same group record. A raid in an unloaded section
rests in its checkpoint, unticked, as vanilla's inactive raid does. Players
save `raid_omen_position` and their outgoing omen intent; sections save
their omen receipts. Export writes each dimension's `raids` saved data with
ints numbered in id order and the raiders' `RaidId` to match; import reads
it back into the centres' sections.

### Oracles

Vanilla draws a raid from unseeded randoms: the raid's own (which also
draws the bar's UUID at construction) and each new raider's. A new
oracle, `RaidOracle` (stage `raids`), runs vanilla raids in VillageOracle's
probe (its in-memory `PoiManager` and claimed POIs) with a real `Raids`
ticked at vanilla's place in the level tick; it replaces each raid's random
by a seeded legacy random after construction (the bar UUID is not
compared) and wraps the raider types' factories so every new raider's
random is seeded from a fixed sequence, the scheme 044d4 uses for summoned
vexes. Traces are `MobAiOracle`'s per mob, plus per tick the raid's saved
fields, the bar (players, name, progress, visibility) and the sound packets.
Scenes need floors out to 112 blocks round the centre. Each slice lists
its scenes; `check_mob_ai.exs` replays them.

### The gate's raid tick budget

The gate measures it in the group bench, `bench/survival_group.exs`, which
VMC-078 used for M3's budget: one owner stepped over the same synthetic
plains, with real loopback survival sessions. 044e7 adds a `raid`
workload: a village built on that terrain at the origin (houses with doors
and beds, job sites, a bell, villagers and a golem), one survival client
kept alive with Resistance at its centre, hard difficulty and Bad Omen V,
so the raid has eight waves, the largest, ravager riders included. Each
wave fights for 1200 ticks, then the harness kills its raiders and steps
on to the next. It reports, as for M3, the owner's tick percentiles,
maximum and ticks above 50 ms over the whole raid, plus the raid call's
own time, the mob count, heap and collections, under `MIX_ENV=bench` with
the full Rust profile; raw samples stay with the ticket. The gate holds
when that tick p99 is at most 50 ms. The flight bench is never used.

## State (December 12, 2026)

Every slice awaits client: the raid (044e1), omens across groups (044e2),
raiders in a raid with the riders steering their ravagers (044e3), ravager
riders (044e4), the bell (044e5), villagers in a raid (044e6), and a whole
raid end to end with its tick budget (044e7). The tests run a raid from an
ominous bottle to a hero's gift over a loopback client, through a clean
stop, a crash, a merge and a split; the group bench's raid holds the
gate's 50 ms p99 (VMC-044e7).

## Awaiting client

M4's first client run, in a test village of houses with beds, job sites,
a bell and villagers, on normal:

1. Drink an ominous bottle outside the village and walk in: Bad Omen turns
   into Raid Omen, and when it runs out the raid's red bar appears and the
   horn sounds. Villagers walk to the bell and ring it; raiders near it
   glow.
2. Fight every wave: pillagers, vindicators breaking doors, evokers with
   their vexes and fangs, witches healing raiders, ravagers, and in wave 5
   a pillager riding a ravager and shooting from its back. A killed
   captain drops the ominous banner, which another raider picks up.
   Villagers hide in their houses during waves.
3. Win: the bar says Victory, villagers come out, cheer and fire rockets,
   and the player has Hero of the Village. Trades are cheaper, and
   villagers walk up and throw gifts.
4. Quit and rejoin during a wave: the raid, its bar and its raiders are
   back.

Each slice's own "Awaiting client" section lists its details.
