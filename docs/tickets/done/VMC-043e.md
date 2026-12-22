# VMC-043e — Water, ambient and End mobs

Status: Done
Milestone: M3
Depends on: [VMC-041b](VMC-041b.md), [VMC-037o](VMC-037o.md).

The rest that spawning and structures bring in M3:

- **Water:** squid and glow squid, cod, salmon, pufferfish and tropical fish,
  dolphins, turtles (eggs and beaches) and axolotls.
- **Monuments:** guardians and elder guardians, with Mining Fatigue.
- **Ambient:** bats.
- **The End:** shulkers (bullets, the shulker box drop) and endermites.

Each mob's own code lives in its own family module (`Valimc.AI.Mobs.*`,
`Valimc.AI.Kind`): its goals, navigation, entity data and the parts of
vanilla's tick it overrides (a move control, a travel, what it does before
and after its AI). Goals two families share go to the shared goal library.

Slices, in order:

- [VMC-043e1](VMC-043e1.md) — endermites and shulkers: peeking, teleports,
  bullets and levitation, the shell drop (Awaiting client).
- [VMC-043e2](VMC-043e2.md) — squid, glow squid and fish: mobs tick one at
  a time, the kernel's water travels, fish move control, schooling, puffing,
  variants and sizes, flopping and air (Awaiting client).
- [VMC-043e3](VMC-043e3.md) — guardians and elder guardians: the guardian
  move control and travel, the beam, thorns, homes, Mining Fatigue
  (Awaiting client).
- [VMC-043e4](VMC-043e4.md) — bats: resting, flying and waking (Awaiting
  client).
- [VMC-043e5](VMC-043e5.md) — dolphins: the smooth swimming controls,
  breathing, drying, leaps, items and Dolphin's Grace (Awaiting client).
- [VMC-043e6](VMC-043e6.md) — turtles: home beaches, travels, eggs laid,
  hatched and crushed (Awaiting client).
- [VMC-043e7](VMC-043e7.md) — axolotls: their brain, playing dead,
  hunting, mid-tick melee on mobs, mob effects (Awaiting client).
- [VMC-043e8](VMC-043e8.md) — catching and releasing fish and axolotls
  with their bucket data (Awaiting client).
- [VMC-043e9](VMC-043e9.md) — aquatic spawn-pack identity and shared
  variants, ages and schools (Awaiting client).
- [VMC-043e10](VMC-043e10.md) — ageable dolphins, squid and glow squid,
  pack babies, growth and dolphin feeding (Awaiting client).
- [VMC-043e11](VMC-043e11.md) — turtle-egg placement events (Awaiting client).
- [VMC-043e12](VMC-043e12.md) — pufferfish sting and damage-admitted
  contact effects, including NoAI contact (Awaiting client).
- [VMC-043e13](VMC-043e13.md) — collision displacement while puffing
  (Awaiting client).
- [VMC-043e14](VMC-043e14.md) — guardian retaliation on refused hits
  (Awaiting client).
- [VMC-043e15](VMC-043e15.md) — physical shulker lids in projectile and
  player attack targeting (Awaiting client).

- [VMC-043e16](VMC-043e16.md) — solid shulker boxes in player movement
  and resting pose/travel (Awaiting client).

- [VMC-043e17](VMC-043e17.md) — solid shulker boxes in mob movement
  (Awaiting client).
- [VMC-043e18](VMC-043e18.md) — one entity simulation per group tick
  across sections, preserving live state (Awaiting client).

- [VMC-043e19](VMC-043e19.md) — opening lids displace owned entities and
  hosted players (Awaiting client).

- [VMC-043e20](VMC-043e20.md) — NoAI endermite lifetime and persistence
  boundary (Awaiting client).

- [VMC-043e21](VMC-043e21.md) — bullet break and block-impact feedback
  (Awaiting client).

- [VMC-043e22](VMC-043e22.md) — player attack-speed attribute and shared
  cooldown calculation (Awaiting client).

- [VMC-043e23](VMC-043e23.md) — restored turtle first-tick growth gifts
  (Awaiting client).

- [VMC-043e24](VMC-043e24.md) — item water observations in dolphin play
  (Awaiting client).

- [VMC-043e25](VMC-043e25.md) — collision-aware breathing-goal observations
  (Awaiting client).

- [VMC-043e26](../VMC-043e26.md) — deferred treasure searches and dolphin
  guidance through breathing and water transitions (Awaiting client).

Acceptance: behaviour fixtures match the oracle.

## Handoff (October 2026)

- Done and verified (Awaiting client): 043e1–043e7. Stage `mob_ai` (50 scenes,
  17463 ticks incl. dolphins, turtles, axolotls) and the targeted stages
  (`combat`, `paths`, `ai_facts`, `animal_facts`, `animals`, `village`,
  `nether_mobs`, `hostile_ai`) pass on the pushed tip.
- Cross-cutting changes siblings should know: mob melee on a mob of the
  same tick lands mid-tick in `MobTicks` (with `{:attack_extra, ...}`), mob
  effects tick only in `MobVitals.base_tick/2`, the MobAiOracle reports
  mob targets by entity id and stops ticking removed mobs.
- Bucket capture, release and saved variants are implemented in
  [VMC-043e8](VMC-043e8.md), with its actual-client gate deferred.
- Aquatic packs now retain shared variants, ages and schools through
  admission ([VMC-043e9](VMC-043e9.md)); actual-client observations are deferred.
- The M3 implementation follow-ups are ready for the combined automated gate.
  The batched client handoff for 043e1–043e26 remains deferred at the user's
  request. Riding and spawn-egg item support remain in their later systems;
  the family is not Done until its client gate passes.

Closed with M3 (October 31, 2026): its client observations passed in the [gate run](VMC-078.md#gate-run-on-the-native-mob-core-october-30-2026) and the [VMC-083 run](VMC-083.md#client-run-october-31-release-67a9072e).
