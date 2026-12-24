# VMC-031c — Fire that spreads, burns blocks away and goes out

Status: Done
Milestone: M5
Depends on: [VMC-031b](VMC-031b.md) (lava's fire),
[VMC-032c6d](VMC-032c6d.md) (campfires), [VMC-095](VMC-095.md)
(containers a block change ends).

Fire could be set, but it then stood still forever: its scheduled tick did
nothing. This slice gives it vanilla's life, in the block rules, so it reads and
writes across the sections of a group like every other rule:

- **Fire's tick** (`FireBlock.tick`): ageing, going out without fuel, in rain
  and of old age, burning its six neighbours away and spreading up to four
  blocks up, with difficulty, damp biomes, rain and infiniburn blocks, only
  near a player as `fire_spread_radius_around_player` says.
- **What burns**: the encouragement and burn odds, the infiniburn tags and the
  damp biomes come from a generated file.
- **TNT** that burns away primes. **Containers** that burn away spill.
- **Portals** open wherever fire appears in an empty frame: lava's, a spreading
  fire's, a fireball's, not only a player's.
- **What sets fire** and was missing: flint and steel and fire charges on
  candles and candle cakes, flint and steel in a dispenser, burning projectiles
  on TNT and candles, water potions putting candles out.

Limits: fire at a group's edge whose neighbourhood the group does not hold waits
and tries again, as fluids do.

Acceptance:

- Whole fires over hundreds of ticks equal vanilla's cell for cell, across
  section lines, in rain, on infiniburn blocks, beside lava, with TNT and in
  portal frames.
- A burning forest keeps the tick inside its budget.
- Nothing a burning container held is lost.
- On the client: a fire eats a house, stops in rain, and lights a portal.

Reference: 26.3 `FireBlock`, `BaseFireBlock`, `SoulFireBlock`, `PortalShape`,
`TntBlock`, `CandleBlock`, `CandleCakeBlock`, `FlintAndSteelItem`,
`FireChargeItem`, `FlintAndSteelDispenseItemBehavior`,
`ServerLevel.canSpreadFireAround`, `Level.precipitationAt`,
`EnvironmentAttributes.INCREASED_FIRE_BURNOUT`.

Results: fire's tick is `rules::burn`, its facts `priv/physics/fire.json`
(FireOracle), the weather and biome reads around it `rules::weather`. Live: all
of the above, lava's fire with the same rules, soul fire, and portals through
`rules::portal`. The `fire` stage replays FireOracle's whole fires against the
block rules cell for cell with their events: across the four sections of a
group, in rain that starts and stops, over the three dimensions, damp biomes,
difficulties and player radii, with infiniburn blocks, lava, TNT, fluids and
portal frames. ExUnit covers a burning container's items, a fire lit across a
section border and portals.

A burning forest: 625 oaks on one section (128 by 128 blocks), lit in 64 places,
burnt out in about 3,000 ticks (`bench/burning_forest.exs`, two runs on a host
under a load of about 30 on ten cores). The whole region tick took 3.1 ms and
3.3 ms at the median and 23 ms and 18 ms at the 99th percentile; the slowest
hundred ticks in a row had a median of 9.2 ms and 8.6 ms. Two ticks of each
3,000 passed 50 ms, alone among fast ones. Before it was lit a tick took 0.04 ms
to 0.11 ms.

Known deviations:

- A fire whose neighbourhood reaches past the group's sections waits and tries
  again; a portal frame that reaches past them is not lit.
- Whether it rains on a cell uses the light of the last commit, not of the
  block changes earlier in the same tick.
- A wind charge does not put candles out, and a player's projectile lights
  blocks without the spawn protection check (`mayInteract`).
- Dispensers do not light sulfur cubes, which do not exist here yet.

Client scenarios, to run with M5's handoff:

1. Light a wooden house: the fire grows, spreads, burns blocks away and goes out.
2. `/weather rain` while something burns in the open: it goes out; under a roof
   it burns on. Netherrack burns through dry weather forever.
3. Light TNT with flint and steel, with a burning arrow and by a fire beside it.
4. Light an obsidian frame with a fire that spreads into it and with a fire
   charge.
5. A dispenser with flint and steel, and with a fire charge; candles and candle
   cakes lit with both and put out with a water potion.

In the client (M5 runs 2 and 3, 24 December), seen: fire over a plank house until it was gone and
out; the plank in the open put out by rain while netherrack burnt on, as in vanilla; TNT by flint
and steel and by a Flame bow; a portal lit with a fire charge.
