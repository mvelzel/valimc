# VMC-034s — The respawn anchor

Status: Done
Milestone: M6
Depends on: VMC-040a (respawn points, the anchor's use)

## What and why

VMC-040a built the anchor's use with beds: glowstone charges it, it sets the
spawn in the Nether and blows up elsewhere. Nothing compares that use with
vanilla's, no test respawns at one, and the arm of who uses one does not move.
This finishes the block, and gives the dispenser (VMC-034z) its charging rule.

## Acceptance

- Oracle stage `sleep` also uses anchors of every charge, with every pair of
  glowstone, another item and nothing in the hands, in each dimension, with the
  spawn unset, set there and elsewhere: what the click does, the state after,
  the items left, sounds, the game event, the message and the arm agree. So
  does whether water around an exploding one spares the blocks.
- A connection test: a player charges an anchor in the Nether, sets its spawn,
  dies and stands beside it for one charge, hears it deplete; with no charge
  left it stands at the world spawn and hears why. Another player sees the
  charge and the arm.
- Its light and comparator level are vanilla's; the point and the charge are
  there after a restart.

## Design

- `Blocks.RespawnAnchor` holds the rules without a session: what a click does,
  the state with a charge more or less, and whether water spares the blocks.
  `Player.SpawnBlocks`, `World.StandUp` and the dispenser ask it.

## Decisions

- 26.3 has a packet of its own for a swinging arm. Players' swings and critical
  hits still went out with the action numbers of the old one, which a client
  reads as waking up or not at all: `Player.Swing` sends the right packet for
  punches and uses, and `EntityPackets.animate/2` takes the actions by name.
- A bed's use swings the arm too, as vanilla's `SUCCESS_SERVER` does.
- Whoever respawns at an anchor hears it deplete, also at a point `/spawnpoint`
  forced, which costs no charge.

## Differences from vanilla

- An explosion in water leaves every block without looking at them; vanilla's
  rays start in the anchor's cell, which then resists more than any can lose.
- The criteria `default_block_use` and `any_block_use` of data packs do not
  exist.
- A swing that starts within the first half of another is sent again; the
  client drops it, as vanilla's server would have.

## Client scenarios

1. In the Nether, charge an anchor four times: each lights another part of it,
   sounds and gets brighter. A comparator behind it reads 3, 7, 11 and 15.
2. Click it with an empty hand: "Respawn point set", its sound, and the arm
   swings once. Die: stand beside it with a charge less, hearing it deplete.
3. Use it up and die once more: the world spawn and "You have no home bed or
   charged respawn anchor".
4. In the overworld a charged one blows up with fire; next to water it breaks
   nothing.
5. A second player sees the first one's arm as it punches and uses the anchor,
   and the crit's stars.

## Reference

`RespawnAnchorBlock`, `ServerPlayer.findRespawnAndUseSpawnBlock`,
`PlayerList.respawn`, `ServerPlayerGameMode.useItemOn`,
`ServerGamePacketListenerImpl.handleUseItemOn`.

## Checks

Stages `sleep` (1,080 uses of anchors, 1,440 respawns), `combat`, `combat_packets`,
`spears`, `redstone` (comparator levels), `block_facts` (light);
`test/sleep_connection_test.exs`; the full suite.

In the client (M6 run 1, 24 December): four charges, the comparator, the respawn beside it with one less, and the blast in the overworld. PASS; how often the arm swung was not clear in the pictures. What a second player sees is in [VMC-097f](../VMC-097f.md).
