# VMC-052a — Statistics

Status: Awaiting client
Milestone: M5 content (`VMC-096`)
Depends on: VMC-052b (objectives with statistic criteria).

Before: the statistics screen stays on "Downloading statistics". Nothing is
counted except the ticks since a player rested, which phantoms read.

After: every statistic whose event ValiMC has counts as in vanilla, is kept with
the player, shown by the statistics screen, readable by objectives, and carried
through import and export.

## Design

**One function.** `Player.Statistics.award(uuid, statistic, count)` counts for a
player from anywhere in a group: its session, a section's rules, a mob's death.
`reset/2` sets one back to zero. A statistic is a custom one's name (`:bell_ring`)
or a type and its value (`{:used, item}`, `{:mined, block}`, `{:killed, type}`).

**Cheap.** An award adds to a map in the group's own memory. A player the group
hosts takes what gathered for it in its own tick. What gathered for a player of
another group goes there at the end of the group's tick, one message a player. No
process is asked and nothing is sent per event. The counters of time go straight
into the player's state in its own tick.

**Kept.** The counts are part of the player's durable state, one record per
statistic type, written at most once a second like the pose. They replace the
separate count of ticks since rest, which an older file still gives.

**Objectives.** The scoreboard publishes which statistics have an objective. An
award looks there once and feeds the score through `Scoreboard.Feed`, so a
hundred awards in a tick are one change in one batch.

**Screen.** The request is answered with what changed since the last answer; the
first answer after joining holds everything.

**Files.** Import and export read and write `players/stats/<uuid>.json` in
vanilla's form. An import keeps the files; a player's is read as it first joins.

## Acceptance

- Movement distances, damage, deaths, kills, time, file, packet, limits and
  objectives equal vanilla's (stage `statistics`).
- Every place vanilla awards a statistic is either counted, or listed here with
  the ticket that brings its event.
- What another group counts reaches the player, and counts survive leaving and
  joining again (ExUnit).

## Result (December 23, 2026)

Counted:

- Time played, in the world, since the last death and rest, and sneaking; leaving
  the game; jumps; every distance a player covers on its own: walking, sprinting,
  crouching, swimming, on and under water, climbing, falling, flying.
- Damage dealt, taken, absorbed, resisted and blocked, in tenths; deaths; killed and
  killed-by types; mob and player kills.
- Mined blocks; used, broken, picked up, dropped and crafted items, crafted also
  from furnaces, smithing tables and merchants.
- Opened containers and work blocks; sleeping in a bed; animals bred; trades and
  talks with villagers; enchanting; raids started and won; bells, targets, note
  blocks tuned, records played, bottles at cauldrons.

The statistics screen, objectives of statistic criteria (`minecraft.used:minecraft.stick`
and the custom ones) and the files of a vanilla world work both ways.

Oracles: stage `statistics` (sequences of awards against the counter, its packets,
its file and the objectives, and the block each menu statistic belongs to). The
stages of movement and of absorbed damage compare the distances and the damage
statistics with a real player's.

Tests: `player_handoff_connection_test.exs` (an award another group makes arrives,
and is there after a new login). The restart is the player file's, which
`player_storage_test.exs` covers.

A slice that brings an event counts it with `Valimc.Player.Statistics.award/3`, or
`used/2` for an item used in the hand. These have no event yet:

| Statistic | Ticket |
|---|---|
| `boat_one_cm` | VMC-046a2 |
| `minecart_one_cm` | VMC-046b |
| `horse_one_cm` | VMC-046c |
| `pig_one_cm`, `strider_one_cm`, `happy_ghast_one_cm`, `nautilus_one_cm`; a carrot or fungus on a stick used | VMC-046d |
| `aviate_one_cm`; a firework rocket used in flight | VMC-046e |
| Honey bottles filled at a hive | VMC-043j |
| Goat horns used | VMC-043k |
| Wind charges used; items given to a sulfur cube | VMC-043m |
| `interact_with_beacon` | VMC-045b |
| Books and quills and written books used | VMC-051b |
| `interact_with_cartography_table`; empty maps used | VMC-051d |
| `interact_with_loom`, `clean_banner` | VMC-051f |
| `fish_caught` and the rod used, `interact_with_stonecutter`; composters, vaults and spyglasses used | VMC-034 |
| `eat_cake_slice` and candles put on a cake, `pot_flower`, `play_noteblock`, `fill_cauldron`, `clean_armor`, `clean_shulker_box`, `use_cauldron` by a bucket, bottles filled at water, armour put on by using it, knowledge books used | none yet |

Not as in vanilla:

- A count of zero is not kept. Vanilla writes one in a few places, such as a furnace
  or merchant result swapped into the hotbar.
- An omen that comes to a started raid of the highest level before its first wave
  counts as `raid_trigger`. Vanilla ignores that omen.

Client scenarios (with the milestone's handoff):

1. Open the statistics screen: General, Items and Mobs fill; walk, mine, craft, open
   it again: the numbers moved.
2. `/scoreboard objectives add dug minecraft.mined:minecraft.stone` in the sidebar;
   mine stone; it counts.
3. Rejoin: the screen shows the same numbers.

Reference: 26.3 `stats.*`, `server.level.ServerPlayer.{doTick,die,awardKillScore,
checkMovementStatistics,checkRidingStatistics,awardStat,resetStat}`,
`world.entity.player.Player`, `world.entity.LivingEntity.actuallyHurt`,
`network.protocol.game.{ServerboundClientCommand,ClientboundAwardStats}Packet`.
