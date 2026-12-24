# VMC-052b — Scoreboards and teams

Status: Done
Milestone: M5 content (`VMC-096`)
Depends on: VMC-053 (commands).

Before: no scoreboard and no teams. `/scoreboard`, `/team`, `/teammsg` and
`/trigger` do not exist, selectors never match a team or a score, and score
text is empty.

After: the world has vanilla's one scoreboard, shared by its dimensions, with
objectives, scores, display slots and teams, changed by commands and by play,
shown to every player, and kept across restarts.

## Design

**Owner.** `World.Scoreboard` is one process for the world. Its state is a
plain value (`Scoreboard.Board`) whose operations are vanilla's rules: each
returns the packets vanilla broadcasts. The owner applies one operation,
publishes the rows it changed in one ETS insert, and sends its packets as one
numbered event to every player. A command changes the board by a call; readers
(selectors, combat, names, text) read the published rows and never call.

**Recovery.** The table belongs to the supervisor, so an owner that crashes
starts from the rows it published last. The world's `scoreboard.dat`, in
vanilla's own format, is written crash-safely by a task about a second after a
change, further apart when writing takes long, and at shutdown. A crash of the
whole server loses at most that second.

**Play.** Groups never call the owner. `Scoreboard.Feed` gathers a group's
changes (kills, deaths, health, removed mobs) in the group's own memory, adds
up repeated ones, and sends one batch at the end of a tick, and only when the
owner has finished the last one. A hundred deaths in a tick are one message. Nothing is
gathered for a criterion no objective has, or for a mob the board does not know.

**Joining.** The connection asks the owner for the board after it is listed as
ready. Broadcasts carry the board's version, and the connection drops the ones
its snapshot already holds.

**Teams and mobs.** When a team exists, a group hands Rust the teams with a
member near its mobs, their collision rule and friendly fire, and again only
when the teams or those players change. Without teams it hands nothing, and a
mob's check is one empty option. Elixir's rules read the same facts through
`Scoreboard.Allies`, by uuid.

**Players.** `Player.Scores` compares the values of the read-only criteria at
the end of a player's tick and feeds the changed ones. It also keeps who hurt
the player last, which credits the kill (`getKillCredit`), and sends the death
message to those its team lets see it.

## Acceptance

- Every executable path of the four commands, `execute if|unless score`,
  `execute store result|success score`, `team=` and `scores=` selectors and
  score text give vanilla's feedback, result, packets and saved form (stage
  `scoreboard`).
- Criteria: dummy, trigger, deathCount, playerKillCount, totalKillCount,
  health, food, air, armor, xp, level, `teamkill.*`, `killedByTeam.*`;
  statistics count with VMC-052a.
- Teams in play: friendly fire, allies among mobs, collisions, death messages,
  names in chat, the tab list and above heads, glowing colour, invisibility.
- The board survives a restart and an owner crash, reaches every group, and is
  sent whole on join (ExUnit).
- `scoreboard.dat` is imported and exported.

## Result (December 23, 2026)

Commands and board. The four commands, `execute if|unless score`,
`execute store result|success score`, selectors' `team=` and `scores=`, and the
score component. `scoreboard.dat` is read and written in vanilla's form, and goes
through import and export.

Teams in play. Friendly fire holds for melee, arrows and tridents (which fly past
an ally), thrown potions, explosions, sweeps, maces and fangs. Mobs do not target
an ally, call their own team's side for help, and an illager on a team is no
longer every illager's friend. A shulker on a team defends it. Slimes, puffer fish
and the dragon spare allies. The collision rule holds between mobs and against
players. Converted mobs, split cubes and an evoker's vexes join the team they come
from, and `/summon` reads a `Team` tag; a dead or removed mob leaves its team and
loses its scores. The client draws the rest from the team packets: tab list and names above heads, glowing colour,
invisible teammates, and its own collisions. Chat, death messages and command
feedback carry the dressed name with its hover and click events.

Oracles: stage `scoreboard` (every command path: feedback, result, packets and
saved form), and seven scenes with teams in stage `illagers` (alliance, a shulker's
defence and the four collision rules), which fail when the teams are left out.

Tests: `scoreboard_test.exs` (restart, crash, versions, import and export, one
batch for a thousand deaths), a kill's criteria in `combat_connection_test.exs`, a
spared player in `projectile_connection_test.exs`.

Not done, against vanilla:

- Lists (objectives, teams, players, scores) are sorted by name. Vanilla's follow
  Java's hash order.
- Score holder suggestions give the selector heads and names, not the options
  inside a selector's brackets.
- `execute` runs `as` players only; its other conditions and stores, and the
  selector option `nbt=`, belong to the rest of VMC-053.
- `/teammsg` is sent unsigned, as every chat message is.
- A team change does not recolour locator bar waypoints: there is no locator bar.
- A spawn egg whose entity data names a `Team` does not put its mob on it.
- The credited killer of a player counts even when that mob is gone from the world.
- A tamed mob takes its owner's team (`TamableAnimal.getTeam`) in whom it and
  its owner fight (VMC-043g), not in pushes, explosions and name colours.

Client scenarios (with the milestone's handoff):

1. `/scoreboard objectives add kills totalKillCount`, show it in the sidebar,
   the tab list and below names; kill mobs; the numbers count.
2. `/scoreboard objectives add hp health` in the `list` slot shows hearts.
3. Two players on a red team with a prefix: name colours in chat, tab list and
   above heads; no damage with `friendlyFire false`; glowing outline is red; a
   teammate under Invisibility is translucent.
4. `/team modify red collisionRule never`: players and mobs of the team walk
   through each other.
5. `/trigger` with an enabled and with a locked trigger, its suggestions.
6. `deathMessageVisibility hideForOtherTeams`: only teammates see the message.
7. Rejoin and restart: the sidebar and teams are still there.

Reference: 26.3 `world.scores.*`, `server.ServerScoreboard`,
`server.commands.{Scoreboard,Team,TeamMsg,Trigger,Execute}Command`,
`server.commands.CommandResponseTracker`, `commands.arguments.{ScoreHolder,
Objective,ObjectiveCriteria,Operation,ScoreboardSlot,TeamColor,Team,Style}Argument`,
`network.protocol.game.Clientbound{SetObjective,SetDisplayObjective,SetScore,
ResetScore,SetPlayerTeam}Packet`, `world.entity.Entity.isAlliedTo`,
`world.entity.EntitySelector.pushableBy`.

In the client (M5 runs 3 and 4, 24 December), seen: a sidebar that counts mined stone, hearts and
a red prefixed name in the list and the chat, a trigger refused and then accepted.
