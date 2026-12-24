# VMC-097f — Two real clients

Status: Done
Milestone: M6
Depends on: the other slices of [VMC-097](../VMC-097.md), whose client runs come first.

Every client run so far had one player. What two players do together is only proven by
tests that speak the protocol, never by two unmodified clients that must show each other
the same thing.

`scripts/minecraft_client.py --second` starts a second client as `ValiMCPal` beside the
first, with its own lock, game directory and input; `minecraft_input.py --second` plays it.
No third is possible.

Scenes, each seen from both screens:

- They walk, sneak, swim, sleep and swing: the other sees the pose, the held item and
  the armour, also over a section's border.
- One boat with both: who got in first steers, both see the paddles, one gets off.
- One chest boat and one chest open for both: a stack moved by one moves for the other.
- An item thrown to the other is picked up; a trade of items by the ground.
- A fight with swords, a shield and arrows: hurt, knocked back, the death message in both
  chats, the respawned player seen again.
- A night slept through with one asleep and one awake, then both asleep.
- The locator bar points at the other, near, far and in the other dimension.
- One leaves and joins again, and is where the other saw them go.

Acceptance: every scene passes on both screens; nothing looks different on one of them
that a test did not already explain.

Client: this ticket is the run.

## Seen in the client

All scenes passed on both screens. What the first run left open was looked at again:

- The second of two in one boat has to click the boat itself: a click on the player
  already in it does nothing, as in vanilla.
- With `advance_time` off a slept night does not turn to morning, as in vanilla.
- After it, the acts of one player were compared packet by packet with vanilla's as another
  sees and hears them: [VMC-097l](../VMC-097l.md).
