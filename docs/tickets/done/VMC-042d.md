# VMC-042d — What a mob is heard and seen doing

Status: Done
Milestone: M5 ([VMC-096](../VMC-096.md))
Depends on: every mob family of M5.

The replays compare a mob's own sounds and entity events. What Mojang's server sends
beside those was drawn from the random and then dropped, or never looked at. Client run
6b saw it first: a baby that is fed shows no green sparkles.

Not only the mobs' sparkles were missing: most steps, the sound of the block a mob or a
player lands on, and the dust of a landing.

## What it does

- **Cues.** A mob's step, its landing's sound and every particle it sends are typed values
  in native code (`mobs::cue`), as a herd makes one every few ticks. A section's tick
  packs those that a player of its group is near enough to get (16 blocks for a sound at
  volume 1 or less, 32 for particles) as finished packet payloads in one binary, and drops
  the rest. A session takes from it what is near its own player (`Protocol.Cues`). What a
  use or a hit between ticks sends goes out as an event of the mob.
- **Steps.** Which types step with their own sound, the stepped-on block's or none comes
  from the facts: `MobAiOracle` calls `playStepSound` of every type. So do the step and
  fall sounds of every block. Variants (wolf, cow, pig, chicken), the ridden, babies and
  turtles choose theirs in their kinds. Crystal chimes louder the longer it is walked on.
- **Landings.** Mobs and players raise the dust of the block past the fall they take no
  harm of, at the block's edge when they hang over it. A fall that hurts sounds of the
  block too.
- **Players** (`Player.Dust`). Dust reaches everybody within 32 blocks, the player too, in
  creative as well. The sounds of a hurting fall go to the others, as the player's own
  client plays them itself. After a mace's smash of something on the ground the next
  landing raises vanilla's extra dust.
- **Players' steps and strokes** (`Player.Steps`) go to everyone else within 16 blocks,
  and nothing is made of them with nobody there. The kernel carries each player's way from
  move to move as `Entity.move` does, through the packet's move and the server's own tick:
  the distance gone, the next step's, whether the server has it on the ground and on which
  block. Mobs use the same rule (`physics::stride`). Sneaking on the ground, flying and
  spectating make no step; ladders, scaffolding and powder snow count the whole way.
  Carpets and snow sound over the muffled block under them, petals and sprouts instead of
  it, and in water a step is a stroke over the muffled ground.
- **Players' splashes** go to the same others: `entity.player.splash`, or past a quarter
  loud the high-speed one, as loud as the player is fast. The kernel carries whether the
  server has the player touching water. A move into water splashes after its step, and
  water that comes over a player, or that it is put into, splashes as its tick begins. One
  that joins in water makes none, nor does a spectator.
- **The server's speed of a player** follows three more of vanilla's rules, which a splash
  and a stroke are as loud as: a rise is a jump when the server, and not the client's last
  word, had the player on the ground; it is one in deep water too; and a move is slowed by
  the block that holds the player up, which a level move does not change. The first also
  decides the jump's food and statistic.
- **Sweeps and damage indicators** start at half the height the player or its target has
  now, crouching or young, no longer at the type's.
- **Squid ink** leaves by the way the body was turned a tick before, as vanilla's does.

## Every `sendParticles` of entities, goals and behaviours

| Call | Particles | |
|---|---|---|
| `LivingEntity.checkFallDamage` | the block's dust | sent, mobs and players; replayed |
| `ServerPlayer.checkFallDamage` | more dust after a smash | sent |
| `AgeableMob.aiStep` | `happy_villager` of a fed baby | sent; replayed |
| `AgeableMob.makeAgeLockedParticle` | `pause_mob_growth`, `reset_mob_growth` | sent; the pause replayed |
| `MushroomCow.mobInteract` (2), `shear` | `smoke`, `effect`, `explosion` | sent |
| `RemoveBlockGoal.tick` (2) | the egg's `item` shards, `poof` | sent; replayed |
| `Entity.sendBubbleColumnParticles` (2) | `splash`, `bubble` | sent for mobs and players; not for items, orbs, boats and projectiles in a column |
| `PowderSnowBlock.entityInside` | `snowflake` | sent, mobs and players |
| `Wolf.actuallyHurt` | armadillo scute `item` flakes | sent; replayed |
| `Squid.spawnInk` | `squid_ink`, `glow_squid_ink` | sent; replayed |
| `Creaking.tearDown` (2) | `block_crumble` of wood and heart | sent by the heart's owner |
| `SonicBoom.tick` | `sonic_boom` | sent; replayed |
| `VibrationSystem` (2) | `vibration` to a warden or allay | sent by `World.Vibrations`; not again for one loaded with a vibration under way |
| `ShulkerBullet` (2) | `explosion`, `crit` | sent |
| `ArmorStand.showBreakingParticles` | oak planks' dust | sent |
| `Player.doSweepAttack`, `damageStatsAndHearts` | `sweep_attack`, `damage_indicator` | sent |
| `Cushion.showBreakingParticles` | wool's dust | no: ValiMC has no cushions yet |
| `FishingHook` (6) | `bubble`, `fishing`, `splash` | no: fishing is VMC-034 |

## Results

- The oracles' levels record particles beside sounds. The replays of mobs, animals and
  villages compare their name, option, place, count, spread, speed and mode, and the
  steps and fall sounds of every type; none is left out any more except the empty sound
  a liquid's step has, which nobody hears.
- The kernels of mobs and items give bit for bit what they gave before, but for what they
  now say of steps, dust and bubbles.
- A section's tick of 300 walking animals with a player among them (`mob_section.exs herd`,
  600 ticks, four runs each in turn) has a median of 1.31 ms after 1.30 ms before; 300
  monsters at night 1.34 ms after 1.33 ms. The animals end in the same places with the
  same randoms. Eight players' survival group (`survival_group.exs`, 270 to 310 mobs) has
  a median of 5.9 and 6.0 ms, where four runs before had 7.1 to 10.1 ms: no slower, and
  the difference is the machine's load, not this change.

- `PlayerStepOracle` has a vanilla player walk, sprint, jump, sneak, climb, wade, dive and
  swim over 44 scenes and gives its moves to a second one as `handleMovePlayer` does,
  which then ticks. All 1,238 step, stroke, chime and splash sounds of 16,002 ticks (101
  of them splashes, 4 high-speed) are the same here, in the same half of the tick, with
  the same volume and pitch where it is not drawn, and so are the way walked, the block
  stood on and whether it touches water. Every tick begins with vanilla's speed; 25 ticks
  whose speed, pose or swimming ends otherwise are left out (below), and the check fails
  past 40. With the three rules of the speed as they were before, 46 of 15,040 were.
- A player that walks with one other three blocks away (`moving_player.exs`: 24,000 moves,
  each with its server tick, three runs each in turn) takes 29.5, 29.4 and 31.7 µs a move,
  after 27.4, 27.7 and 28.1 µs before: about 2 µs more, of which the steps' own sounds, one
  in eight moves, are a part.

## Differences left

- The server's own speed of a player differs from vanilla's in one tick of 640 in these
  scenes: its tick takes the ground from the block found under the player and not from its
  client's word, so its friction differs at an edge, and a swim begins a tick early. By
  its source vanilla also pushes a player by the current once more as a packet brings it
  into flowing water, and with each packet in lava; the scenes have still water only.
  These rules are older than this ticket.
- A rider's own splash, when its mount wades into water, is not sent; the mount's is.
- A move that is corrected makes no step or splash, where vanilla's step has already
  sounded.
- What a sculk sensor hears of a player's steps still goes by `World.Footsteps`, which
  counts from the first move near it.
- A passenger's landing with its mount sounds of its own fall, not of the block.
- Particles from a use or a hit go to everybody who tracks the mob; the client drops
  those farther than 32 blocks itself.
- The flag for the extra dust after a smash is not saved with the player.

## Acceptance

- Every `sendParticles` call of 26.3's entities, their goals and behaviours has a row
  here: sent, or the reason it is not.
- The oracles' levels record particles beside sounds, and the replays of mobs compare
  name, place, count, spread and speed; steps are compared for every type.
- A landing player's dust and sound reach the player and those around them.
- A walking, swimming and splashing player is heard by those around it and not by its own
  client, as vanilla's is; a sneaking one is not.
- No tick workload of [measurements](../../performance.md) is more than 10% slower: steps
  and dust of far mobs are sent to nobody.

Client: feed a calf; jump from four blocks onto grass and stone; watch a cow walk and a
zombie fall; shear a mooshroom; stand over a bubble column. With two clients: walk, sneak,
swim and jump into water beside the other.

## Client result

On the unmodified client: a fed calf's sparkles, dust and block sounds under a landing,
steps of cows, pigs and zombies in the subtitles, bubbles over soul sand, a shorn mooshroom's
puff. Players' steps and splashes are heard by a second connection in tests; the client run
had no second player that walks.
