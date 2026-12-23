# VMC-045b2b — Building the wither, and wither roses

Status: Planned
Milestone: M5 bosses ([VMC-096](VMC-096.md))
Depends on: [VMC-045b2a](VMC-045b2a.md).

Soul sand and skulls stay blocks. They become a wither.

## Scope

- Three wither skeleton skulls on a T of soul sand or soul soil, the last one placed by a
  hand or a dispenser, become a charging wither: not on peaceful, in any direction.
- A dispenser puts a skull only where it completes a wither, else on whoever stands there.
- `summoned_entity` for the players within 50 blocks.
- What a wither kills leaves a wither rose, as a block or as an item.
- A wither rose withers who touches it, and an open eyeblossom poisons a bee.

Acceptance: every pattern vanilla takes and none it does not; the pattern may lie across
sections; a rose or eyeblossom nobody touches costs nothing.

Reference: `WitherSkullBlock`, `DispenseItemBehavior`, `LivingEntity.createWitherRose`,
`WitherRoseBlock`, `EyeblossomBlock` of 26.3.
