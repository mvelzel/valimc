# VMC-097c — Mobs across a section's border

Status: Done
Milestone: M6
Depends on: [VMC-030](VMC-030.md).

A group holds up to 8 × 8 sections, and some looks for others stop at a mob's own one.

- Bees, frogs, a wither's heads, a warden's suspects and cubes that push see what is in
  the sections around, as vanilla's box does.
- An owner in another group is not away: wolves and cats come to it.
- A spear's charge also hits boats, minecarts and mobs of the next section.
- Two happy ghasts with riders do not pass through each other.

Acceptance:

- Each scene laid over a border gives what the same scene inside a section gives, tick by
  tick (`mob_crossing`).
- The raid and mob workloads of [measurements](../../performance.md) do not get slower by
  more than 5%.

Client: a wolf left behind as its owner walks far off; an iron golem and a zombie, or a
village under a raid, where two sections meet.

## Decisions

- **Guests.** The sections of a group tick one after the other in one process. For its call
  a section takes in the mobs of the sections beside it that are within three chunks (48
  blocks) of one that turns. They are sensed, pushed, hit and changed as its own, but take no
  turn, and then go home. So every look, brain, hit and push works over a border at once, and
  each has one owner at any time. The alternative, reading the sections around under their
  locks, needs a second path for all that changes another mob.
- Those a turn changed come back as `visited`, and their owners' rows, trackers and saves
  follow. What an effect does to another mob (a bite, a jockey, a flower, a gift, a ram, a
  blast, a zombie's victim) lands in the section that holds it (`Section.Mobs.land`).
- A section whose entities a plan holds still lends copies: its mobs are seen but not
  changed until the plan is done.
- **Light, biomes and inhabited time** beyond a section's own chunks were unknown to its
  mobs, so they took the next section for dark plains. They are read there now.
- **Owners.** An animal asks for its owner when it does not sense it. Its group looks it up
  among all players: one in another group is `abroad`. The animal does not sit down, and
  teleports to it as vanilla's does, by the handoff every entity uses.
- A villager that dies tells who murdered it to the villagers it saw, also over a border.
- A spear's charge hurts boats and minecarts. Boats' and minecarts' speed is known for it.
- A happy ghast someone rides bars others, in the native call and where a player steers.

## Checks

`mob_border_test` lays each scene over a border and inside a section and compares place,
motion, turn and health of all in it after every tick, to the last bit: an iron golem and a
zombie, a zombie that turns a villager, a frog's bite, two cows with a calf, a warden
pushed by animals, a wither's heads, and a spear through a boat. `mob_crossing` is the
stage of vanilla worlds, so the scenes are a test and not in it. The connection tests have
the wolf and the ghasts.

## Speed

Before against after, `MIX_ENV=bench`:

| Workload | Change |
| --- | --- |
| Raid, processor work per tick (four pairs, efficiency cores only) | +3.3% instructions (32.9 → 34.0 million), +1.3% cycles |
| Raid, median tick | not settled: single runs land in a fast or a slow state of the shared machine |
| 8 players, median tick (before the savings below) | +3% to +6% |
| Generated world with mobs, mean tick | no difference |

The first version cost the raid 8 to 9% of its median tick. Its village lies on the corner of
four sections, so most mobs are guests of three others every tick. Since then a guest that is
still to tick is not reported twice, guests' turns are not taken out of the tick one by one,
a row's attributes are not worked out again while overrides and equipment are the same, and
names hash faster. The rest is what the mobs now see that they did not before. It was measured
on this branch before it went on top of the rest of M6.

## Differences left

- Mobs do not see or pick up items of the next section
  ([VMC-041b](VMC-041b.md)), and a boat picks up only mobs of its own
  ([VMC-046a2](VMC-046a2.md)).
- A melee hit lands after the turns of the attacker's section. The victim in a section that
  ticks later moves with it in the same tick, as in vanilla; one that ticks earlier or beside
  the attacker moves at its next.
- Two groups that touch do not see each other's mobs. The regionizer joins groups whose
  mobs simulate that close.
- A charging mob's spear hits a cushion only while somebody sits on it.
- A slime does not hurt an iron golem it touches without attacking it.

## Seen in the client

A tamed wolf follows over a section's border and is beside its owner after a teleport; an iron
golem and a zombie fight over the border; twelve cows in a pen across it push each other apart
without jumping.
