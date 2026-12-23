# VMC-039d — Lightning, snow and ice, cauldrons filling

Status: Awaiting client
Milestone: M5
Depends on: [VMC-031c](VMC-031c.md) (fire), [VMC-006b](done/VMC-006b.md) (the
weather), [VMC-047a](done/VMC-047a.md) (redstone components),
[VMC-037q](done/VMC-037q.md) (Channeling's effects).

Rain and thunder only showed: nothing froze, no snow lay, no cauldron filled and
no lightning struck. This slice gives the weather its work:

- **Precipitation** (`ServerLevel.tickPrecipitation`), in the random phase of
  the block rules (`rules::storm`): water freezes where it is cold, dark and not
  surrounded by water; snow falls and builds up to
  `max_snow_accumulation_height`, lifting what stands in it; cauldrons fill with
  water or powder snow. Biome temperature and height decide which. Snow and ice
  melt beside light.
- **Thunder** (`tickThunder`): every simulated chunk rolls in a thunderstorm,
  even when `random_tick_speed` is 0. A struck column goes to a task
  (`Valimc.World.Lightning`), which picks the nearest lightning rod within 128
  blocks, else a living entity under the sky, else the ground.
- **The bolt** (`Entity.LightningBolt`): its life and flashes, fire by
  difficulty and `fire_spread_radius_around_player`, 5 damage to everything
  around it, a rod's redstone pulse, copper turned younger along random walks. A
  bolt that only shows (`visual`) neither burns nor hurts.
- **What it changes**: creepers are charged, pigs become zombified piglins and
  villagers witches (not in peaceful), mooshrooms change colour unhurt, turtles
  die, items and orbs go, crystals explode.
- **Channeling** tridents in a thunderstorm, and `/summon lightning_bolt`.

Decisions:

- The chunk rolls, their positions and the precipitation draw from the level
  random in vanilla's order. A roll that strikes hands the random's state over
  with the column, so the target and the trap's roll draw on from it as vanilla
  does; the region's own random goes on without those draws.
- A bolt ticks with the section's clouds and fangs; what it does to blocks are
  two block rule actions, `spark` and `conduct`.
- The skeleton horse trap belongs to VMC-046c. Its roll is made here and its
  bolt only shows; `Lightning.trap/2` is where the horse goes.

Acceptance:

- Storms over hundreds of ticks equal vanilla's cell for cell and event for
  event, and strikes fall where vanilla's do.
- What a bolt hits is hurt, changed or destroyed as in vanilla, and it is gone
  after its flashes.
- On the client: snow piles up, water freezes, a storm's lightning strikes a rod
  and lights a lamp.

Reference: 26.3 `ServerLevel` (`tickThunder`, `tickChunk`, `tickPrecipitation`,
`findLightningTargetAround`, `findLightningRod`), `Biome` (`shouldFreeze`,
`shouldSnow`), `LightningBolt`, `LightningRodBlock`, `WeatheringCopper`,
`SnowLayerBlock`, `IceBlock`, `CauldronBlock`, `LayeredCauldronBlock`,
`Entity.thunderHit` and its overrides, `SummonEntityEffect`.

Results: all of the above is live. The `storms` stage replays StormOracle's
scenes through the live rules and the live bolt: 72 storms of 400 ticks across
the four sections of a group, with their cells, level events, lifts, hits and
thunder rolls equal in every tick (snow and its layers, freezing and melting,
cauldrons, rods and copper, fires lit). It also compares 900 thunder strikes:
the bolt's place, whether it is a trap's and the random's state after. ExUnit
covers what a bolt does to the entities around it, a strike reaching the section
that holds its rod, the lift of growing snow and Channeling's conditions.

Known deviations:

- A skeleton trap's strike shows its bolt, but no horse comes (VMC-046c).
- A strike lands when its task has run, a tick or so after its roll, on the
  group's entities as they stood at the roll. Spectators are never its target.
- Rolls of a section whose blocks are busy with a write are not made up later,
  like the rest of its random phase.
- Water at the group's edge counts a neighbour cell the group does not hold as
  water, so it does not freeze from that side; copper is not cleaned past the
  group's edge, and a bolt hits only what its group holds.
- A player who already burns does not burn a tick longer from the hit.
- Growing snow lifts players, mobs, items and orbs, not boats and other objects.
- Item frames, armour stands, cushions and copper golems are not modelled, so
  nothing happens to them; the lightning advancements wait for advancements.
- A lightning rod does not switch a copper bulb (bulbs have no redstone rule
  yet), and copper still does not weather by itself (its random tick is not
  live), so only placed copper has an age to clean.

Client scenarios, to run with M5's handoff:

1. `/weather rain` in a snowy biome: snow lies and grows to the game rule's
   height, a pond freezes from its shore, a cauldron fills with powder snow; a
   torch melts snow and ice around it. In plains a cauldron fills with water.
2. `/weather thunder` with a lightning rod nearby: strikes land on the rod with
   thunder and flashes, a lamp beside it lights for a moment, and weathered
   copper under it turns younger.
3. `/summon lightning_bolt` on grass (fire on normal, none on easy), and beside a
   creeper, a pig, a villager and a mooshroom.
4. A Channeling trident thrown at a zombie, and at a lightning rod, in a
   thunderstorm and in clear weather.
5. `/summon lightning_bolt` beside the player: hurt, the hit sound, no lasting
   fire without the flames around.
