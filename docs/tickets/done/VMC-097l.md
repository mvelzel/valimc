# VMC-097l — What others see and hear of a player

Status: Done
Milestone: M6
Depends on: [VMC-097j](VMC-097j.md).

A client run drew half of a bed that was gone, and the search for it showed that nothing
compared what a second player gets from an act with what vanilla sends. About 85 acts
(digging, placing, using, eating, throwing, fighting, riding, wearing) were played by one
player beside another, once against Mojang's own server and once against ours, and the
packets of both players compared.

**Wrong, and fixed**

- Half of a bed stayed drawn after its other half was broken by hand, when the two stood
  in different 16-block cubes, although the server and the client's own rules knew it was gone.
- A block's change went out after the acknowledgement of the act that made it, so a
  client first put the old block back.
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
- A player who stepped or was knocked over a section's border blinked for others: removed
  and spawned again, without its hurt colour. Of 60 steps over a border one did inside a
  group, and five to seven between two groups.

Acceptance:

- Each of these over two connections (`test/bystander_connection_test.exs`) or in the
  test of its module.
- The same acts against both servers differ only as named below.

## Seen in the client

A bed over a border broken by hand 16 times and in creative 8 times: nothing stayed drawn.
Ten stones mined in a row went without a stutter. With two clients the other saw and heard
the digging, placing, lighting, throwing, eating and hurting, the armour changed after a
walk over a border, and the tool that broke. The first run found the splinters of a broken
tool only on its owner's screen; dirt lay about, which looks the same. With diamond tools
and helmets, in four tries of four the other saw the blue splinters too.

A player knocked over a border at five ticks a second, filmed by the other: before the fix
it was gone for two frames and back without its red in one film of 11, after it in none of
12, nor on two walks there and back. So few films only agree with the tests, which cross
40 times each and fail without the fix.

## Decisions

- Which effects are instant, how each damage type sounds, the sound of placing a block and
  the score's field come from the oracles' facts.
- The half bed is a matter of time alone. A proxy between client and server changed one
  thing a run, 16 breaks each: the order of the packets, their kind and 10 ms more left 13 to
  15 beds half drawn; 30 ms more, or bursts sent every 50 ms, none. The acknowledgement
  after the change left 15. Vanilla answers at its next tick; ours answered at once. So
  after a break at the edge of a cube a connection holds back all it sends for 50 ms, in
  order (`Codec.hold/1`). Other breaks are answered at once, as before.
- One function (`ItemUse.broke/3`) ends a worn-out item. Its event goes before the empty
  slot, because the client takes sound and splinters from what the slot still shows.
- A section publishes at the end of its own tick, so a player between two is in the rows of
  neither for a moment, or in those of both. Rows of both are joined, its row lies where it
  stands, and an observer keeps a player that no row holds, but that is online and near, for
  three updates of 50 ms (`EntityMembership`). Mobs and items need none of this: 80 cows
  and stones thrown over a border inside a group were each spawned once. It costs a
  connection 3 µs per update with 400 entities in view.

## Differences left

- After an act the owner gets its whole inventory where vanilla sends the changed slot,
  and no copy of neighbouring blocks that did not change.
- The score reaches the client at death, not with every orb.
- A thrown trident sounds from where it was thrown, not from the trident: others learn
  of the entity up to a tick later.
- Swapping hands sends the new equipment instead of the event that swaps it.
