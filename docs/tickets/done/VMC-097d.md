# VMC-097d — Small habits, water on fire, and what a world keeps

Status: Done
Milestone: M6
Depends on: [VMC-030](VMC-030.md).

**Mobs**
- An angry zombified piglin near a bed keeps its player awake.
- Copper golems weather while dying; a dying snow golem leaves its snow; foxes with chorus
  fruit and stew; a parrot's gift; babies among packs that spawn; the equipment of a
  structure's zombies and drowned; a bat without AI hanging from the top of its block.

**Players**
- A falling anvil or stalactite wears the helmet and hurts less through it.

**Water and fire**
- Burning projectiles in a cauldron, armour stands under a splash, entities on powder snow.

**World files**
- The wandering trader's timer, warden warnings, `DeathLootTable` on mobs; a moving piston
  caught by an explosion.

Acceptance:

- Each compared with vanilla's classes in the stage of its family, or in a region test.
- What a world keeps goes out to a vanilla world and comes back.

Client: sleep beside an angry zombified piglin; an anvil on a helmet; burning arrows shot
into a cauldron; a water bottle thrown at a burning armour stand; a dying snow golem's trail.

## Answers

| Point | Answer |
|---|---|
| A parrot's gift | Vanilla has none. A cat's gift in the morning and a cookie killing a parrot were right already. |
| Warden warnings | A player's `warden_spawn_tracker` was already read and written. |
| A falling stalactite | It wears the helmet as an anvil does (`#damages_helmet`). |
| Entities on powder snow | Minecarts were right. Boats now fall into it slowly and are held when they fell far; VMC-097k does items, orbs, TNT and falling blocks. |

## Decisions

- The server has one timer for its wandering traders (`World.TraderTimer`), as vanilla: it
  gathers the groups' players, draws one and tells that player's group to try. It is saved
  in its own file and goes to and from a world's `wandering_trader.dat`.
- What a pack shares (babies after the first, the rabbits' kind, whether zombies are babies,
  the spiders' effect) waits in the group by the pack's number until each member's first
  tick, where a mob finishes its spawn. The last 512 packs are remembered.
- What a structure's mob draws to wear goes beside its template's own data as vanilla's
  text, so a generated mob is read by the same code as one of a vanilla world.
- `DeathLootTable` and its seed stay in the text a mob keeps, and are read when it dies.
- A block on its way in a piston drops as the block it moves, also in an explosion.
- A fast fall ends at a ray towards water, cobwebs, berry bushes and what is climbed
  (`Entity.move`), for boats and minecarts.
- A splash puts out armour stands only; what it does to mobs and players is in
  [097i](VMC-097i.md).

## Differences left

- The trader's timer counts only while a player is in the overworld, and in steps of the
  game's time.
- A pack whose members wait for their first tick longer than 512 later packs begins anew.
- A frog of a pack that drew to be a baby can breed at once, not after twenty minutes.
- A riding fox does not get off before a chorus fruit moves it.
- A falling block told to hurt that is neither an anvil nor a stalactite hurts as a
  stalactite, and `FallHurtAmount` and `FallHurtMax` are not kept.

## Seen in the client

An anvil costs a helmet durability and hurts less through it; a burning arrow goes out in a full
cauldron and a burning armour stand under a splash of water; a snow golem's trail ends where it
died. The angry piglin beside the bed is held by a test.
