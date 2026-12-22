# VMC-037q — Enchantment effects

Status: Done
Milestone: M4
Depends on: [VMC-037n](VMC-037n.md) (melee), [VMC-037o](VMC-037o.md)
(projectiles), [VMC-077d](VMC-077d.md) (the enchantment definitions).

Every 26.3 enchantment works on tools, weapons, armour, bows, crossbows,
tridents and maces through the effect components of the pinned data pack
(`priv/registry/enchantments.json`, `EnchantmentMetadata`), checked against
the oracle. Nothing names an enchantment in code: a hook asks the engine for
an effect component, and the engine answers from the definitions.

## What exists

VMC-037n, 037o, 017a3 and the loot work left these live, each reading the
definitions or the loot tables:

- Damage protection and immunity (Protection, its four variants, Feather
  Falling, Frost Walker's hot-floor immunity), for players and mobs.
- Attack damage and knockback (Sharpness, Smite, Bane of Arthropods'
  damage, Knockback); Sweeping Edge's attribute.
- Unbreaking's wear removal; Vanishing's drop; Looting in loot tables and in
  equipment drop chances; Fortune and Silk Touch in block loot.
- Efficiency and Aqua Affinity by formulas written by hand; Respiration by
  name in the air rules.

Missing: every `post_attack` effect (Fire Aspect, Bane's slowness, Thorns,
Channeling, Wind Burst), Mending, Silk Touch's `block_experience`, the bow
and crossbow enchantments, the player's trident and mace with theirs, the
spear's Lunge, Depth Strider, Swift Sneak, Soul Speed, Frost Walker's ice
and the Curse of Binding.

## Design

- **One engine, in Rust.** `valimc_core::enchant` compiles the definitions
  once into typed effects: every `LevelBasedValue` form the pack uses
  (`linear`, `clamped`, `fraction`, `levels_squared`, `lookup`), every value
  effect (`add`, `set`, `multiply`, `remove_binomial`), every entity and
  location effect (`all_of`, `apply_mob_effect`, `ignite`, `damage_entity`,
  `change_item_damage`, `explode`, `summon_entity`, `play_sound`,
  `spawn_particles`, `apply_impulse`, `apply_exhaustion`, `replace_disk`,
  `attribute`) and every requirement (`entity_properties`,
  `damage_source_properties`, `match_tool`, `random_chance`,
  `enchantment_active_check`, `location_check`, `weather_check`,
  `all_of`, `any_of`, `inverted`, block and fluid predicates). A form outside
  these fails the install, so a data change cannot be silently ignored.
  - Value hooks (`modifyDamage`, `getDamageProtection`, `processAmmoUse`,
    `processProjectileCount`...) fold the stack's enchantments in vanilla's
    order and return the value.
  - Entity hooks (`doPostAttack`, `runLocationChangedEffects`, `tick`,
    `doPostPiercingAttack`, `onHitBlock`, `onProjectileSpawned`) return a
    list of **actions** (ignite an entity, apply an effect, damage an item,
    summon lightning, explode, impulse, replace blocks, add or remove an
    attribute modifier, play a sound). The engine never touches the world;
    the owner of the entity applies the actions as its own hurt and effect
    paths do, so the same plan serves a player in Elixir and a mob in Rust.
  - Random draws come from the caller's random (the entity's), so a draw
    lands where vanilla's does.
- **Mobs** call it in Rust (`mobs::living::enchantments` becomes a thin
  adapter over the engine). **Players** call it by NIF
  (`Native.enchant_*`); each call is a short pure fold, well under 1 ms.
  `Valimc.Protocol.EnchantmentEffects`, the older Elixir reader, still
  answers players' melee damage, knockback, protection and Unbreaking under
  their stages; each moves onto the engine when its path changes.
- **Oracle.** `EnchantmentEffectOracle` builds stacks with real
  enchantments and runs vanilla's `EnchantmentHelper` hooks over a matrix of
  levels, items, targets and damage sources: values directly, entity effects
  through a recording level (the actions taken, their order and draws).
  Stage `enchantment_effects` replays it against the engine through the
  NIF. Each slice adds its hooks' cases.

## Slices

Each slice is one commit series, landed on `main` when its cases pass.

### q1 — The engine, armour and tools

- The engine with every form above; the oracle and its stage.
- Existing hooks move onto it: protection, immunity, damage, knockback,
  attributes, item damage, equipment drops.
- Attributes from enchantments on players' armour and tools as vanilla's
  `forEachModifier` adds them: Efficiency, Aqua Affinity, Respiration, Depth
  Strider, Swift Sneak, Sweeping Edge, Blast and Fire Protection's
  attributes; the hand-written formulas go.
- Silk Touch's `block_experience`; Mending (`repair_with_xp`: an orb repairs
  a random damaged Mending item first, `ExperienceOrb.repairPlayerItems`).
- Frost Walker's ice and Soul Speed's speed, wear and particles
  (`location_changed`, `tick`); Curse of Binding (`prevent_armor_change`) in
  inventory clicks.

Acceptance: the oracle's cases for these hooks pass; an Efficiency V
pickaxe, Silk Touch on an ore, Mending repairing from orbs, Frost Walker on
water and Soul Speed on soul sand behave as vanilla in a connection test.

### q2 — Melee and Thorns

- `post_attack` for players' and mobs' melee: Fire Aspect, Bane of
  Arthropods' slowness, Thorns (from the victim's armour on the attacker,
  with its armour wear), as `doPostAttackEffectsWithItemSource` runs them,
  for both sweeps and direct hits.
Acceptance: the oracle's post-attack cases pass; a Fire Aspect sword sets a
zombie alight, Thorns hurts a zombie hitting a player and wears the armour,
a zombie's Fire Aspect sword sets a player alight.

### q3 — Bows and crossbows

- Power (arrow damage), Punch (arrow knockback), Flame (`projectile_spawned`
  ignites the arrow), Infinity (`ammo_use`), for players and skeletons.
- Multishot (`projectile_count`, `projectile_spread`), Piercing
  (`projectile_piercing`: the arrow passes through that many bodies, never
  the same twice), Quick Charge (`crossbow_charge_time` and its sounds), for
  players, pillagers and piglins.

Acceptance: the oracle's cases for these hooks pass; the projectile fixtures
gain shots from enchanted bows and crossbows and match.

### q4 — Tridents

- The player's trident: its charge and throw (`TridentItem.releaseUsing`),
  its flight and hit (`ThrownTrident`: 8 damage, Impaling against
  `#sensitive_to_impaling`), its pickup, and its wear.
- Loyalty (`trident_return_acceleration`: the return), Riptide
  (`trident_spin_attack_strength`: the spin launch in water or rain and its
  attack), Channeling (`hit_block` and `post_attack`: lightning in a
  thunderstorm).

Acceptance: the oracle's trident cases pass; a thrown Loyalty trident
returns, Riptide launches in rain, Channeling calls lightning on a zombie
in a thunderstorm.

### q5 — Maces and spears

- The mace's smash attack (`MaceItem`: the bonus by fall distance, the
  landing knockback, the fall reset) with Density
  (`smash_damage_per_fallen_block`), Breach (`armor_effectiveness` in the
  armour reduction) and Wind Burst (`post_attack` explode: the wind burst
  that launches the attacker).
- The spear's charge and jab (`KineticWeapon`, `PiercingWeapon`) where
  players use them, with Lunge (`post_piercing_attack`: the impulse, the
  exhaustion and the wear).

Acceptance: the oracle's mace and spear cases pass; a Density mace's smash,
Wind Burst's launch and Lunge's dash behave as vanilla.

### Not in this ticket

Luck of the Sea and Lure need fishing, which ValiMC does not have yet; their
value hooks are in the engine and its oracle cases, and act when fishing
lands. Channeling's lightning waits for lightning bolts (VMC-039, after M4):
its `summon_entity` effects do nothing until then.

## Implementation

### q1a — The engine, attributes, Silk Touch and Mending (October 31, 2026)

- **Engine.** `valimc_core::mobs::living::enchant` (`mod.rs` types,
  `parse.rs`, `eval.rs`): every effect component of the pinned pack parses
  into typed effects, and its forms are those listed above; the hooks fold
  values in Java floats and answer actions. It lives in `LivingFacts`
  (`enchant`), so mobs reach it in Rust; players reach it through
  `valimc_nif::enchant` and `Valimc.Living.Enchant`. The `armor` slot group
  now holds the body slot, as `EquipmentSlotGroup.ARMOR` does.
- **Oracle.** `EnchantmentEffectOracle` runs vanilla's `EnchantmentHelper`
  on enchanted stacks against real entities and damage sources in a probe
  level with the data pack's entity and damage type tags: every
  enchantment's attribute modifiers in every slot, Unbreaking's draws by
  seed, block experience, Mending's repair, ammunition use and piercing by
  ammunition, Multishot, Loyalty, the fishing values, Quick Charge, Riptide,
  attack damage, knockback, Breach and Density against eight victims and
  five sources, Looting's drop chance, and protection and immunity. Stage
  `enchantment_effects`: 3,533 cases, all equal.
- **Players' attributes.** `Living.Armor.attributes/1` adds the modifiers
  the equipment's enchantments give (`enchanted`) and sends each attribute
  with its base and modifiers when it changes: burning time, oxygen bonus,
  mining efficiency, submerged mining speed, sneaking speed, sweeping
  damage ratio, water movement efficiency and explosion knockback
  resistance. Mining speed, air, burning, Blast Protection's knockback and
  the player kinetics' water drag (Depth Strider) read them; the
  hand-written Efficiency and Aqua Affinity formulas and the Fire
  Protection table are gone.
- **Silk Touch.** A harvest's experience goes through the tool's
  `block_experience` where the block drops it by `tryDropExperience`.
- **Mending.** An orb a player touches is taken at once; its experience
  repairs a random damaged item with Mending first
  (`ExperienceOrb.repairPlayerItems`), and only the rest is given.

Tests: `enchantment_effects_test.exs` (attributes, Silk Touch, Mending); the
stages `enchantment_effects`, `player_mining`, `player_armor`, `player_air`,
`damage_protection`, `fluid_travel`, `swim_steering`, `explosion`,
`player_kinetics`, `server_movement`, `block_loot`, `combat`,
`hostile_ai`, `mob_ai`, `enchantments` and `equipment` pass.

### q1b — Soul Speed and the Curse of Binding (October 31, 2026)

- **Location and tick effects.** `Player.Enchantments.tick/1`, in the
  player tick: when its block changes, each piece's `location_changed`
  effects run with the player's view (the block below that affects its
  movement, its flying, its speed in blocks a second); a changed piece first
  stops the old one's (`stopLocationBasedEffects`). Attribute modifiers they
  add are kept in the session (`enchant_location`) and sent when they change:
  movement speed with the effects' modifiers, the rest alone. Each piece's
  `tick` effects send their particles and sounds. Soul Speed thus speeds the
  player on soul blocks, keeps the speed in the air after, wears the boots
  one in 25 block changes, and leaves souls behind.
- **Curse of Binding.** `Menu.may_pickup?/4` (`ArmorSlot.mayPickup`): an
  armour slot keeps a piece with `prevent_armor_change` from a survival
  player's pickup, shift-click, swap, throw and collect.
- **Frost Walker's ice was not placed yet.** Its `replace_disk` plan was
  computed, but frosted ice did not age and melt; q1c places it.

Tests: the connection test "Soul Speed boots on soul sand speed the player
up until it steps off"; the Binding test in `enchantment_effects_test.exs`.

### q1c — Frost Walker's ice (December 11, 2026)

- **Frosted ice in the block rules** (`rules/ice.rs`, `FrostedIceBlock`):
  placing it schedules a tick in 60 to 120; a tick, when one in three comes
  up or fewer than four of its neighbours are frosted ice, ages it if the
  brightest raw light around it (sky darkened by the time of day) exceeds
  11 minus its age minus its light dampening; unless it melted, it ticks
  again in 20 to 40. At age 3 it melts (`IceBlock.melt`: water with its neighbours told, nothing where
  water evaporates) and makes its frosted neighbours age as well. A
  neighbour change melts it when fewer than two neighbours are frosted
  ice. The dampening comes from the block facts, handed to the rules with
  their facts.
- **The disk.** `Player.Enchantments` runs `replace_disk` (`ReplaceDisk`):
  it reads the disk's cells from their owners, keeps those that pass the
  definition's predicate (a water source with air above), and asks each
  section's owner to change them (`Region.edit_blocks/2`). The owner places
  only cells no living body's box overlaps (`unobstructed`) and runs their
  placement, so each piece of ice schedules its own melting.
- **The oracle.** `GrowthOracle ice` runs 60 seeded scenes of a 16 × 16
  pond where a walker freezes disks of water with frosted ice while blocks
  around change, and compares every tick's blocks; stage `frosted_ice`.

Tests: the connection test "Frost Walker boots freeze the water within
their radius"; stages `frosted_ice`, `growth` and the block-rule stages.

Deviations: only living bodies (players and mobs) keep ice from forming;
vanilla also counts boats, minecarts, primed TNT and end crystals. Mobs
wearing Frost Walker boots do not freeze water, since mobs run no location
effects yet. The disk's game event has no listener. A frosted neighbour in
another owner's section counts as not frosted, so ice at an owner's edge
may melt a little sooner.

### q2 — Melee and Thorns (October 31, 2026)

- **Mobs hurt.** A hit carrying `post_attack` (a player's hit and each
  sweep, a mob's melee from `mob_hit`) runs `combat::post_attack` after it
  hurts a mob: the mob's equipment's effects (Thorns), then the attacker's
  weapon's (Fire Aspect, Bane's slowness), from the mob's own random, and
  only when there is an enchantment to run, so an unenchanted fight draws
  nothing. Effects on the mob apply there (fire by its burning time, effects,
  a worn piece's wear); those on the attacker come back in the hurt's
  outcome (`post_attack`) to the player's session.
- **Players hurt.** `Player.Enchantments.struck/3`, from `Player.Hurt`, runs
  the worn pieces' effects (Thorns hurts the mob through its owner's hurt
  path, caused by the player, and wears the piece) and a melee attacker's
  weapon's on the player. Thorns' own hurt carries no post-attack, so it
  never answers itself.
- Not run: effects on a mob that attacks another mob (its Thorns), and the
  Thorns of a mob hit by a sweep.
- **Oracle.** 240 `doPostAttackEffectsWithItemSource` cases: Fire Aspect I–III,
  Bane I–V and both, against Thorns I, III and X on a zombie, a spider and a
  player, melee and by arrow, each from one seeded random shared by the
  level and both bodies; what each party took and the chestplate's wear
  equal vanilla's.

Tests: the connection test "a Fire Aspect sword sets a zombie alight; Thorns
hurts the zombie hitting back"; stages `enchantment_effects` (3,773
cases), `combat`, `guardian_hurt`, `dragon_damage`, `mob_ai`, `hostile_ai`,
`nether_mobs`, `animals`, `village` and `projectiles`. The shulker lid
reach test fails now and then on `main` too.

### q3 — Bows and crossbows (October 31, 2026)

- **Drawing ammunition** (`ProjectileWeaponItem.draw` and `useAmmo`): a
  shot takes as many arrows as the weapon's `projectile_count` (Multishot's
  three), the first from the ammunition by its `ammo_use` (Infinity takes
  none and shoots an intangible copy), the others intangible copies. A
  crossbow loads them all into `charged_projectiles`.
- **Shooting** (`ProjectileWeaponItem.shoot`): each arrow at its angle in
  the weapon's `projectile_spread` (Multishot's 10 degrees each side): a
  bow turns the yaw, a crossbow turns the view about the player's up
  vector, with a shot sound and pitch per arrow; the weapon wears a point
  each and stops when it breaks.
- **Charging**: the charge time is the crossbow's `crossbow_charge_time`
  (Quick Charge's quarter second off per level) and its sounds the
  highest-levelled `crossbow_charging_sounds`.
- **Arrows** (`Entity.Projectile.arm/3`, for players' shots and skeletons'):
  an arrow keeps its weapon, pierces what the weapon's `projectile_piercing`
  gives for its ammunition, and takes `projectile_spawned` (Flame: 100
  seconds of fire). On a hit its base damage goes through the weapon's
  `damage` effects (Power) before the speed and critical bonus; the
  weapon's `knockback` (Punch) pushes along the arrow's horizontal motion,
  less the target's knockback resistance (`doKnockback`, players and mobs);
  the post-attack effects run. A piercing arrow passes what it pierced (the
  kernel skips those ids), flies on after a hurt, is gone after its count,
  and stops piercing when it hits a block. The pierce level is sent.

Tests: the connection tests "a Multishot, Quick Charge III crossbow loads
three arrows from one in ten ticks" and "an Infinity, Flame, Power V bow
keeps its arrow and shoots it burning"; stages `projectiles`,
`shulker_bullets`, `shulker_bullet_hurt`, `shulker_body_box`,
`enchantment_effects`, `hostile_ai` and `combat`.

Not shot yet: firework rockets from crossbows, and pillagers' and piglins'
crossbows (VMC-044d's illagers).

### q4 — Tridents (October 31, 2026)

- **The player's trident** (`TridentItem`): raised unless its next wear
  breaks it (or with Riptide out of water and rain); after ten ticks a
  release throws it (`Entity.Projectile.trident/2`, from the rotation at
  2.5 with the player's motion): it wears a point, leaves the hand (a
  creative player keeps it and its trident is creative-only) and plays the
  highest-levelled `trident_sound` or the throw.
- **Impaling.** A trident's hit (a player's or a drowned's) takes its item's
  `damage` effects on its 8, with the `trident` source, and runs the
  post-attack effects with the item as the weapon.
- **Loyalty.** A thrown trident holds its item's
  `trident_return_acceleration` (sent as its loyalty). Once it has dealt
  its damage, or stuck for more than four ticks, it turns back to its owner
  in the group (`ThrownTrident.tick`): toward the owner's eyes at 0.05 per
  level, without physics, with the return sound once; with no owner here
  its item drops where it is. It never despawns while one may pick it up.
  A stuck trident is taken like an arrow; one on its way back only by its
  owner, into the inventory.
- **Riptide.** In water or rain, a release launches the player along its
  look at the enchantment's `trident_spin_attack_strength` and spins it for
  20 ticks: the first living body its box meets is attacked for 8 with the
  trident's enchantments, and the spin ends with the player thrown back
  (`checkAutoSpinAttack`). The client launches itself, as vanilla's does.
- **Channeling waits for lightning.** Its `hit_block` and `post_attack`
  effects summon a lightning bolt in a thunderstorm; ValiMC has neither
  lightning bolts nor thunderstorm strikes (weather effects, VMC-039, are
  after M4), so a summon does nothing yet.

Tests: the connection test "a Loyalty trident thrown at the ground comes
back to its thrower"; stages `projectiles`, `hostile_ai` (drowned
tridents), `enchantment_effects` and `entity`.

### q5a — The mace (October 31, 2026)

- **Smash** (`MaceItem`): a mace swung after a fall of more than 1.5
  blocks, not gliding, deals the `mace_smash` damage with its bonus added
  before the critical (`getAttackDamageBonus`: 4 a block for three blocks, 2
  for the next five, 1 after, plus the mace's
  `smash_damage_per_fallen_block` effects a block: Density). After a hurt
  the player stops falling (up at 0.01, its fall distance reset) and the
  ground, heavy or air smash sound plays (`Melee.attack/1` takes a
  `bonus`).
- **Breach.** A melee hit carries its weapon; a mob's armour share takes
  the weapon's `armor_effectiveness` effects
  (`CombatRules.getDamageAfterAbsorb`, clamped to 0..1).
- **Wind Burst.** A hit carries the attacker's fall distance, ground and
  flying (`attacker_motion`) for the post-attack requirements; Wind Burst's
  `explode` on the attacking player pushes it up by its knockback
  multiplier, with the wind burst sound and gust.
- Not yet: the smash's knockback of the bodies around the target, and Wind
  Burst's push of others than the attacker.

Tests: the connection test "a mace swung after a two-block fall smashes for
its bonus and stops the fall"; stages `combat`, `hostile_ai`,
`enchantment_effects`, `damage_protection`, `mob_ai` and `guardian_hurt`.

### q5b — The smash's knockback and Wind Burst's burst (December 11, 2026)

- **Smash knockback** (`MaceItem.knockback`, `Valimc.World.Smash`): after a
  smash hurts its target, the player's session hands the smash to the
  target's owner, which pushes every living body but the attacker and the
  target whose box meets the target's grown by 3.5 and that stands within
  3.5 of it: `(3.5 - distance) × 0.7` (doubled after a fall of more than 5
  blocks, less its knockback resistance) away from the target, and 0.7 up.
  The group's players near the target are pushed by their sessions, which
  send their new velocity. The attacker's tracking players see the smash's
  dust (level event 2013).
- **Wind Burst** is now an explosion like a wind charge's
  (`Explosion.wind_burst/3`): no damage, no blocks, the burst's knockback
  multiplier on every push. It goes off at the attacking player through its
  section's owner, so the attacker and every body around it are pushed, and
  the players near it get the explode packet with the wind burst sound
  (`ExplosionOracle packet` now covers the wind charge's small and large
  packets).

Tests: `smash_test.exs` (the push by distance, fall and resistance, and
whom it reaches); the connection tests "a smash knocks back the bodies
around its target" and "Wind Burst's burst at the player lifts it and
pushes the bodies around it"; stages `explosion`, `combat` and
`enchantment_effects`.

Deviations: no body is allied, tamed or a marker armour stand, which
vanilla leaves out. The attacker's own push now arrives once the burst's
owner has run it, a moment after the hit rather than within it. Wind
Burst's block triggers (doors, buttons) wait for the wind charge's block
interactions.

### q5c — The spear (December 11, 2026)

- **Jab** (`PiercingWeapon.attack`, `Valimc.Player.Spear`): the `stab`
  player action, at full attack charge (`minimum_attack_charge`), stabs
  every living body along the look between the spear's reach ends
  (`attack_range`, longer in creative, the far end further by the player's
  movement along the look), with the blocks' collision shapes cutting the
  look short (`getHitEntitiesAlong`, in `Valimc.Living.Spear`). A stab
  (`Player.stabAttack`) deals the strength-scaled attack damage with the
  enchantments' share through the one hurt path. There the native stab
  pushes the body by 0.4 and by the weapon's knockback whether it hurt or
  not; the `spear` damage type itself pushes nothing. The magic critical
  hit, the damage indicator, the spear's wear and 0.1 exhaustion follow.
  Then the attack strength starts over and Lunge runs. The hit sound plays
  to everyone if a body was hit, and the attack sound and the spear's stab
  swing (`attack_animation`, now in the combat facts) to the others. An
  attack packet does nothing while a spear is in the main hand.
- **Charge** (`KineticWeapon.damageEntities`): using a spear raises it,
  with its use sound to the others, and starts its contact memory over.
  Each tick past its delay, each body along the look that the charge has
  not met within its contact cooldown is remembered. If any of the
  dismount, knockback and damage conditions holds (time raised, the
  player's speed along the look, its speed toward the body), the body takes
  an unscaled stab of 1 plus the relative speed by the damage multiplier.
  A charge that met a body sends entity event 2, on which the client plays
  the hit sound.
- **Lunge** (`post_piercing_attack`, after a jab and after a melee
  attack): the main hand's effects under the player's requirements (no
  vehicle, not gliding, not in water, creative or food above 6). The
  impulse along the look (JOML's float quaternion) is sent to the player,
  then the exhaustion, the wear and the lunge sound.

Tests: `CombatOracle spears`, 640 cases of jabs and charges with one to
three zombies (reach, speeds, enchantments, game modes, attack charge and
contact memory). Each case compares each zombie's health and motion, the
player's motion and exhaustion, the sounds, particles, magic hits and the
spear's wear (stage `spears`; the oracle's player is no `ServerPlayer`, so
its check mirrors Lunge's food requirement and creative wear). Also the
connection tests "a spear's jab stabs the zombie along the look and Lunge
pushes the player on" and "a raised spear charging into a zombie stabs it
by the speed toward it", and stages `combat_facts`, `combat` and
`enchantment_effects`.

Deviations: a mob's speed in a charge is its published velocity rather
than its change of position over the last tick. Only living bodies that
the player's group owns are stabbed: no other players (PvP) and no
interaction entities or other objects. Nothing rides yet, so no stab
dismounts and no vehicle's speed counts. The contact memory is timed by
the use's ticks rather than the game time, which is the same while the use
lasts. Lunge's impulse gives no post-impulse fall grace
(`applyPostImpulseGraceTime`).

## Client scenarios

- **Efficiency and Mending** (q1a): an Efficiency V diamond pickaxe breaks
  stone without the crack lagging behind; a damaged Mending pickaxe in the
  hand mends from orbs, and the experience bar fills only once it is whole.
- **Depth Strider** (q1a): Depth Strider III boots walk on a pool's floor at
  land speed.
- **Bows and crossbows** (q3): a Multishot crossbow shoots three arrows in
  a fan; Quick Charge III charges in half a second with its own sounds; a
  Flame bow's arrows burn; Infinity keeps the last arrow; a Piercing IV
  crossbow's arrow passes through a line of zombies; Punch II knocks one
  back further.
- **Soul Speed and Binding** (q1b): Soul Speed III boots run fast on soul
  sand with souls trailing; a Binding chestplate cannot be taken off in
  survival but can in creative.
- **Mace** (q5a): a mace swung after a jump off a few blocks smashes a
  zombie with the smash sound; Density raises it; Wind Burst launches the
  player up after the smash.
- **Frost Walker** (q1c): Frost Walker II boots walking over a pond freeze
  a disk of frosted ice under the player, never under a zombie standing in
  the water; the ice cracks and melts back to water within seconds in
  daylight, sooner in the sun than under a roof.
- **Smash knockback and Wind Burst** (q5b): a smash on one zombie of a
  group knocks the others away from it, harder after a long fall; Wind
  Burst's burst pushes the zombies around the player and a second player
  nearby, with the wind burst sound and gust.
- **Tridents** (q4): a thrown trident flies and sticks; Loyalty III brings
  it back into the hand; Impaling V kills a drowned faster; Riptide III in
  rain launches the player and its spin hits a zombie.
- **Spear** (q5c): an iron spear's jab (the attack key) hurts a zombie 3
  to 4 blocks ahead with the spear sound and stab swing, and a second
  zombie behind it too; a zombie closer than 2 blocks is missed. Holding
  use while sprinting into a zombie stabs it and knocks it back with the
  charge's hit sound, harder the faster. Lunge III lunges the player
  forward on every jab and tires it, but not in water.
- **Fire Aspect and Thorns** (q2): a Fire Aspect sword sets a zombie
  burning; a zombie hitting a player in Thorns III armour is hurt now and
  then, with the thorns sound and the armour wearing.

Seen on the client in M4's runs; [VMC-084](VMC-084.md#client-runs-item-1) says what was not.
