# Testing with the real client

A client run checks what only a player's screen can show: that things look, sound and
feel right. What a test or a vanilla oracle already proves is not repeated here. One
tester agent plays; one client runs at a time, across all checkouts, but for the scenes
of [VMC-097](tickets/done/VMC-097.md) that need two players.

## Playing

Start the server the handoff names, then the client, each as a tracked background
process (Codex: `exec_command` with `tty: true`, escalated once for the session):

```sh
/usr/bin/python3 scripts/minecraft_client.py --evidence .local/client-tests/TICKET/run-01
/usr/bin/python3 scripts/minecraft_input.py session
```

The client joins `127.0.0.1:25565` by itself as `ValiMCTest`, an operator, muted, with
subtitles on. Everything happens through the second program, in one session that stays
open: write it a line, read its answer. Claude Code has no terminal to write to: it calls
`minecraft_input.py CMD CMD ...` with a command per argument.

A scene for two adds `minecraft_client.py --second` (`ValiMCPal`, no operator) with its own
run directory, played by `minecraft_input.py --second CMD ...`.

Computer use on the window works too, but only for menus is it as good. The same tester
did three tasks both ways: sorting a barrel took 64 s with the program and 62 s with
computer use, a minecart ride 25 s and 76 s (without a picture of the climb), a fight 85 s
with one death and 167 s with three and no kill.

```text
say /summon minecart ~ ~ ~2 | wait 300 | aim @n[type=minecart] | use | wait 300 | shot
keydown w | shot 9 400 | keyup w
```

The answer has the new chat lines and the path of one picture sheet; open that. The
commands are at the top of `scripts/minecraft_input.py`.

- **Do much in a line, wait little.** Stage, act and film in one line, and give several
  scenarios a line each. `until TEXT` waits for a chat line instead of a guess.
- **Film what moves.** `shot 6 300` while the keys are down, not one picture afterwards.
- **Slow the game down** for anything that needs a reaction or a close look: a fight, a
  jump, a cart on a curve. `say /tick rate 5` makes everything four times slower, and the
  player with it, so wait longer; `/tick freeze` and `/tick step 5` stop the others. Set it
  back to 20.
- **Aim by command**: `aim @n[type=boat]` or `aim X Y Z`. Commands such as `/tp ... facing`
  look from the feet and end up too high.
- **Look at the whole picture**, at its full size. A doubt ("unclear", "obscured") means a
  better picture, once, from closer by or slower.
- `/tick sprint 1d` passes waiting time. Commands, `/summon`, `/give` and creative mode may
  stage anything; the behaviour under test itself is played.
- With an inventory open, click its own hotbar row: a click outside throws the held stack.
  The held stack hides the slot under the pointer: `move` away before a picture. Two presses
  on a slot within 250 ms are a double click: `wait 300` between a click and a drag from it.

A restart or reconnect of the client is a new launch with the next run number. Never use
the Launcher, the server list or an account. Stop the client and the server with their own
processes and check that both are gone.

## Reporting

Every scenario is PASS, FAIL, PARTIAL or NOT RUN, a line each, added to the run's report
as it goes. A FAIL has the steps, what was expected and seen, the log lines, and its
picture (`--keep NAME`); go on after it. Other pictures need no saving. Say what looked
wrong even if no scenario asked. After each batch read the server's log and the client's
`game/logs/latest.log` for errors. The tester changes nothing in the repository.

## Handing off

The primary writes the scenarios so that the tester needs no ticket: how to stage each,
what to do, what must be seen. It leaves out what needs a second player and what tests
prove. A run is a coherent batch of about 30 minutes at `low` reasoning effort, against a
frozen release (`mix release --path`) with its own world, and comes at a player-visible
milestone. It then fixes what failed and puts the result in the tickets, in a line.
Evidence stays in the ignored `.local/client-tests/`.

The client is the installed vanilla one behind a [patched SDL](mouse-testing.md), in a
fresh game directory; the user's own settings, account and pointer stay out of it.
