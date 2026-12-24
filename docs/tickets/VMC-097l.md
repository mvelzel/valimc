# VMC-097l — What others see and hear of a player

Status: In progress
Milestone: M6
Depends on: [VMC-097j](VMC-097j.md).

A client run drew half of a bed that was gone, and the search for it showed that nothing
compared what a second player gets from an act with what vanilla sends. About 85 acts
(digging, placing, using, eating, throwing, fighting, riding, wearing) were played by one
player beside another, once against Mojang's own server and once against ours, and the
packets of both players compared.

**Wrong, and fixed**

- A block's change went out after the acknowledgement of the act that made it, so a
  client first put the old block back. Vanilla acknowledges on the connection's next tick.
- A player who crossed into the next section under the same owner stayed bound to the old
  section's frames for those who watched: they saw no more armour, flags or moves.
- Nobody could light a campfire or a candle by hand.
- `/effect` with instant health, instant damage or saturation did nothing.
- Digging threw no dust, for the digger or for others; placing a block was silent for
  others; most uses of an item did not swing the arm for others.
- Only hits by an attacker sounded; falls, fire, drowning and the rest were silent, and
  the hurt player heard its own twice.
- A tool, armour or shield that wore out vanished without its sound and splinters.
- Breaking the upper or far half of a two-part block in creative left its other half to
  drop.
- The score on the death screen was always 0.

Acceptance:

- Each of these over two connections (`test/bystander_connection_test.exs`) or in the
  test of its module.
- The same acts against both servers differ only as named below.

Client: a bed over a border broken from either half, many times, leaves nothing drawn.

## Decisions

- Which effects are instant, how each damage type sounds, the sound of placing a block and
  the score's field come from the oracles' facts.
- One function (`ItemUse.broke/3`) ends a worn-out item. Its event goes before the empty
  slot, because the client takes sound and splinters from what the slot still shows.

## Differences left

- After an act the owner gets its whole inventory where vanilla sends the changed slot,
  and no copy of neighbouring blocks that did not change.
- The score reaches the client at death, not with every orb.
- A thrown trident sounds from where it was thrown, not from the trident: others learn
  of the entity up to a tick later.
- Swapping hands sends the new equipment instead of the event that swaps it.
