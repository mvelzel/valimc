# VMC-010i — Hardcore worlds

Status: Done
Milestone: M7
Depends on: VMC-010h. Slice 010i of [VMC-098](../VMC-098.md).

`hardcore=true` makes a new world hardcore. It stays what it was made, as in vanilla: the setting
says nothing about a world that is there.

- **Where it is kept**: `hardcore` in the world's `settings.json`, written when the world is made or
  imported. Exports write it to `level.dat` (`difficulty_settings`), beside the difficulty.
- **What it does**: clients learn of it at login and show the other hearts and the other death
  screen; the difficulty is hard whatever `/difficulty` or the settings ask
  (`MinecraftServer.setDifficulty`); who respawns becomes a spectator (`handleClientCommand`).
- Nobody is banned: vanilla no longer does that either. An operator can give a mode back.

Client runs of M7 (2026-12-26), all passed: hardcore hearts, a fixed difficulty, and the world
watched after death.
