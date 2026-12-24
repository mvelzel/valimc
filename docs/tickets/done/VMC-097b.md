# VMC-097b — Hands, projectiles, boats and rails

Status: Done
Milestone: M6
Depends on: [VMC-030](VMC-030.md).

**Hands**
- A compass used on a lodestone points to it, a stack gives one away, and the compass
  forgets a lodestone that is gone (`LodestoneTracker`), with its advancement.
- Shears on the tip of kelp, weeping, twisting and cave vines stop its growth.
- A mob head clicked on a note block's top is placed.
- A block placed into a mob, boat or minecart is refused by the server.

**Projectiles**
- One breaks a chorus flower, a decorated pot and, as a trident, dripstone; the rule
  `projectiles_can_break_blocks` and `mobGriefing`'s part in it.
- A TNT minecart and an arrow at an item frame blame who sent them.

**Boats, minecarts and rails**
- A boat takes a lead; an armour stand and a rideable minecart it stands in push each
  other.
- A detector rail reacts at once over a section's border; a comparator reads an unopened
  loot minecart by opening it, as vanilla does.

Acceptance:

- Each compared with vanilla's classes in a stage, or, for hands, over a connection.
- A lodestone compass survives a restart and goes to and from vanilla worlds.

Client: a lodestone compass set, the lodestone broken; a vine shorn; an arrow at a
decorated pot and a chorus flower; a boat led by a lead.

Results:

- **Hands and projectiles** came first: a lodestone compass is the player's session's
  (`Player.Compasses`), and a block a projectile breaks is one rule action.
- **Boats on leads** use the mobs' pull (`physics::lead`) in the boats' own kernel call.
  Seven scenes of the `boats` stage compare the pull, the turn, the snap and a quad lead
  tick by tick. A boat takes the block it stood on last from its velocity, which differs
  from vanilla only when a push changed it the tick before.
- A broken vehicle's fence knot goes with its death record, so every way a boat ends lets
  the knot go.
- **Who lit it:** TNT and TNT minecarts keep the player or mob whose flint, burning arrow
  or explosion set them off, over a restart and to and from vanilla worlds, and the blast
  hurts in their name. What a creative player's blast takes off a wall leaves nothing.
  An imported TNT's owner is taken for a player.
- **Armour stands** are in no minecart's way, as in vanilla; the `minecarts` stage has
  scenes with vanilla's own.
- **A comparator** that reads a loot minecart rolls its loot at the end of the minecart's
  tick. It also does so through a block that conducts nothing.
- **A detector rail** over a border already reacts at once inside a group since VMC-081j;
  a test holds it now.
- A respawned player is told of to those who saw them die as well as to those near the
  respawn point: one who came straight back kept their dead body for others.

Not here: a moving empty minecart takes a **boat** aboard in vanilla, with whoever sits in
it; ours pushes it on. It is in the [backlog](../../backlog.md) for M7.

In the client (M6 run 2, 24 December): the lodestone's needle before and after it broke, a shorn vine, the flower, the pot and amethyst under arrows, a boat led, turned, tied to a post and cut off, a stand pushed by a minecart. PASS.
