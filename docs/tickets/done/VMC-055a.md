# VMC-055a — Backups while the server runs

Status: Done
Milestone: M5
Depends on: [VMC-077f](VMC-077f.md) (the log), [VMC-010](VMC-010.md).

Until now an operator had to stop the server and copy the world folder. Nothing
stopped two servers from opening one world, and nothing said which version wrote it.

## Behaviour

- **`/backup`** (operators of level 4, the console and RCON): `/backup` makes one
  now and reports its size and time, `/backup list` shows the kept ones,
  `/backup status` the running or last one. `backup_hours` makes them on a schedule
  (off by default), `backup_keep` says how many stay (10).
- **Restore**, with the server stopped: `mix valimc.restore BACKUP WORLD`, or
  `bin/valimc eval` in a release. It checks every file against the backup's
  digests first, keeps the world it replaces beside it under another name, and
  refuses a world a server has open.
- **Lock.** A server, an import, an export and a restore hold the world folder's
  `session.lock`; a second one is refused with its reason.
- **Format.** `format.json` records ValiMC's format number and Minecraft's data
  version. A world of a newer format, or of another data version, is refused at
  start instead of being misread. A world without the file is format 1.

## Design

A backup equals what a crash at one instant would have left, so recovery is the
code that already runs after a crash.

1. The log stripes stop deleting segments (`Log.retain/1`, until the backup or its
   process ends).
2. Every other file is copied. Checkpoints are replaced whole by a rename and only
   hold durable frames, so any version of one copied now is no newer than step 3,
   and the frames after it are still in the log.
3. The cut: all eight stripes stand still at once for as long as the slowest needs
   to finish its append, and each says how long its segments are. Commits wait in
   their mailboxes; no owner waits for a stripe. One instant for all matters,
   because a frame on one stripe may rest on a durable one of another.
4. The segments are copied up to those lengths, then the manifest is written and
   the folder renamed from `NAME.partial`. A backup without a manifest is not one.

A file that has not changed since the last backup (inode, size and time) is linked
to it, not copied. Generation's snapshot and scratch file are left out, as after a
crash.

Acceptance:

- A world backed up under play restores to a state the server could have crashed
  in: every section and player loads, and an item moved between two groups' or
  players' inventories exists once.
- A backup that fails, or a server that dies during one, leaves the world and the
  older backups as they were, and the log prunes again.
- A changed byte in a backup is found before anything is replaced.
- The tick does not wait: the cut is measured under load.
- Restoring in the client: build, back up, break it, restore, join.

## Results

- `test/backup_test.exs`: four backups of a log written without pause, across all
  eight stripes and while segments are pruned, each hold everything up to one moment
  without a gap. Two more tests hold one stripe back and show that the others stand
  still, and that segments stay for as long as a backup needs them; both fail
  without the code they cover.
- A generated world of 169 loaded chunks (10 MiB): a backup takes 0.1 s and the log
  stands still for 0.4 to 1.1 ms. Changed, killed hard, restored and started again,
  it has the backup's blocks and mobs.
- **Found on the way: a crash could lose durable changes.** The first section to load
  opened the log, and others loading meanwhile looked at an index that was still
  empty, so they loaded without their frames and later wrote over them. Any start
  with more than one section to load could hit it. Every load now waits until the
  whole log is indexed (`Storage.Log.frames/3`), with a test.
- A mob summoned with a plain string as `CustomName` broke every message naming it.

Left out: compressing a backup, and copying it to another machine (an operator's
tool does both to the folder). No format needs upgrading yet, so `WorldFolder` only
has the place for the first step.

Client: back up while playing, break what was built, restore, join and find it.

Client run 5, December 24, 2026: a backup taken in play brought a broken building back after a restore.
