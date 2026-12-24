# VMC-037r — Players fighting players

Status: Done
Milestone: M5
Depends on: [VMC-037q](VMC-037q.md), [VMC-006d](VMC-006d.md); follows
[VMC-057a](VMC-057a.md).

An attack on another player did nothing: melee only looked for mobs and objects, and
no ticket covered the gap. Projectiles, explosions and thrown potions already reached
players.

## What it does

- **Melee on a player**: the full attack of `Player.attack` (charge, criticals, sprint
  knockback, enchantments, sweeps, the mace's smash) and the spear's jab and charge.
  A spectator cannot be hit; attacking oneself disconnects, as in vanilla.
- **The `pvp` rule and teams**: `canHarmPlayer` for melee, spears, projectiles and
  sweeps; a sweep spares the attacker's own team.
- **Shields**: a blocked axe hit puts the shield on cooldown and lowers it
  (`BlocksAttacks.disable`), from players and mobs alike.
- **Item cooldowns** (`ItemCooldowns`): one table per player with the clientbound
  packet, used by the shield and by every item with a `use_cooldown` (ender pearls had
  their own counter before). Respawning clears it.
- **Thorns and post-attack enchantments** reach the attacking player.
- **Death messages** name the player who killed and, for a named weapon, the item.

## Decisions

- An attack crosses sessions that may live in different groups, so it is two messages
  and never a call. The hit goes to the target's session, which resolves armor, shield
  and health and answers with the outcome (hurt or not, health before and after); the
  attacker's session then does what follows a hit: knockback, wear, sounds, exhaustion.
  Within one group both run in the same tick. A mob's owner still answers at once and
  runs the same second half.
- The target's session decides whether the attack is allowed, because it holds the
  current state of the body.
- The attacker aims with the published row of the target, as it does for tracking.

## Also fixed

A value thrown in a session (an item the save cannot encode, for example) stopped the
whole group and everyone in it. `Player.Host` now ends that one session, as it does
for exceptions and exits.

## Checks

`test/player_combat_connection_test.exs` runs two connections: a sword's hit seen on
both sides, creative targets, attacking oneself, armor with Thorns, a shield and an
axe, `pvp` off, friendly fire, a sweep and a spear. `test/abusive_client_test.exs`
covers the thrown value. The client run is part of the M5 gate
([VMC-096](../VMC-096.md)).

## Client result

Against a second, scripted player on the unmodified client: a full hit threw it back three
blocks and a sprinting one over five; critical hits, a bow and a mace's smash with its dust;
its hits hurt and pushed the client's player, and a raised shield stopped them; an axe put
its shield down; `pvp` off kept it whole; the death message named the sword; and it was
seen again after it respawned.
