# VMC-097i — Hurts, food and sounds a player meets

Status: Planned
Milestone: M6
Depends on: [VMC-030](done/VMC-030.md).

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
- TNT knows who lit it, and so do its kills (`PrimedTnt.owner`).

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
