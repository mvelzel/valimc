# VMC-097i — Hurts, food and sounds a player meets

Status: Done
Milestone: M6
Depends on: [VMC-030](VMC-030.md).

An audit of the done tickets' stated limits against the code found these missing, and in
no ticket.

**Hurts**
- A player or mob with its head in a solid block suffocates (`Entity.isInWall`).
- Twenty-four or more bodies pushing in one place hurt each other
  (`LivingEntity.pushEntities`, `max_entity_cramming`).
- A splash water bottle hurts endermen, blazes, striders and snow golems, puts out what
  burns and wets axolotls (`AbstractThrownPotion`).
- A Riptide spin hits players (`checkAutoSpinAttack`).
- Death messages tell how: the fall from a ladder, vines or a high place, whose blow it
  was, whom they fled (`CombatTracker.getDeathMessage`).

**Food and hands**
- Chorus fruit teleports who eats it; suspicious stew gives its flower's effect.
- Buckets are heard by others, steam in the Nether, and one of a stack fills although the
  inventory is full.
- A dispenser puts armour on a player.

**Sounds**
- A breaking splash or lingering potion, a burp after a meal, the chime of every fifth
  level, Thorns.

Acceptance:

- Damage, targets and messages compared with vanilla's classes in stages; the rest over a
  connection.
- Suffocation and cramming cost nothing measurable in the workloads with many mobs.

Client: sand falling on the player's head, chorus fruit and a stew eaten, a splash bottle
heard breaking.

Results so far:

- **Suffocation** reads one more flag of the block facts (`suffocating`). A mob asks it of
  the cells its eyes are in, in its own turn; a player's session does each tick. A player
  under one block alone crawls, as in vanilla, and is not hurt.
- **Death messages** come from `Living.CombatLog`, the player's own log of what hurt it.
  The stage `combat_log` compares 4,532 messages with vanilla's `CombatTracker`. The weapon
  named is the one the attacker hit with, where vanilla names the one it holds at the
  death.
- **Food:** `Player.Eating` has the sounds the others hear, the swallow and burp, and
  chorus fruit's teleport. A stew's effect lasts, so one with saturation feeds every tick.
- **Water bottles**, the glass of a breaking potion, Thorns' sound and the chime of every
  fifth level are sent. A potion with only custom effects breaks as vanilla's does.
- **Buckets** are heard, water that boils away smokes, and what finds no room drops.
- **A dispenser** dresses a player in front whose place is free; mobs come first, where
  vanilla takes whoever comes first in the section.
- **A Riptide spin** hits players. It does not end at a wall, which only the client knows.
- **Cramming** counts as vanilla does: mobs, players, boats and minecarts whose boxes meet,
  over a section's border too, and of those the ones that ride nothing. A mob asks it in its
  own turn, right after its pushes; a player is told by its section and takes the hurt in its
  session. While fewer than the rule's number are in the cells around, nothing is compared.
  `cramming_test.exs` has cows in a pit, which stop dying at 24, minecarts among them, the
  rule at 0 and a player. A player whom only carts, boats and players crowd, with no mob
  ticking in the section, is not hurt.

## Seen in the client

Sand over the head darkens the view and hurts; chorus fruit and a suspicious stew do what they
should; a splash bottle is heard breaking and hurts a blaze and an enderman; thirty cows in one
pen die down to 24, and a player among them "was squished too much".
