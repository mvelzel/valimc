# The test client's input

How the dedicated test client of [client testing](client-testing.md) takes input without
touching the user's pointer. A tester needs none of this.

`scripts/minecraft_client.py` runs the vanilla 26.4.1 client, whose files
`scripts/fetch_minecraft_client.py` collects, with a patched SDL
library (app ID `local.valimc.minecraft-client`). The patch takes pointer positions from the
events themselves for menus and the camera, disables cursor warps and confinement, and
serves a socket. Minecraft's classes and the Launcher's own folder are untouched.

## Build

SDL's source is kept under the ignored `research/tools/SDL`, pinned to
`ab5541ec5d4377dcc20a701897437f07ba71566f`; the patcher refuses other revisions and keeps
unexpected edits. Build in the main checkout, whose wrapper all worktrees launch:

```sh
python3 scripts/patch_sdl_mouse.py
cmake -S research/tools/SDL -B .local/sdl-mouse-build -DCMAKE_BUILD_TYPE=Release -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF -DSDL_STATIC=OFF -DSDL_SHARED=ON
cmake --build .local/sdl-mouse-build --parallel 8
python3 scripts/prepare_minecraft_client.py
```

Never overwrite the library during a run. Startup prints `ValiMC internal-pointer backend`
and `ValiMC input bridge listening`.

## Input bridge

The client listens on `valimc-input-<hash>.sock` in the user's temp directory, hashed from
the checkout, so each worktree drives its own client. The game consumes a batch as SDL
events on its own event pump, with logical focus and without activating the app. A batch
has at most 16 KiB, 512 actions and 60 s; `scripts/minecraft_input.py` splits longer ones.
Text waits up to 5 s for the text field it goes into, and `field closed` for it to close, so
commands follow each other as fast as the game takes them at any tick rate.
Minecraft drops the first motion after it captures the mouse; the bridge spends that on
motions of nothing. It moves the pointer 100 ms before a click presses, so that closing a
screen does not turn the camera.

The pictures are the game's own (F2), so they need no access to the screen.
`.local/client-tests/current` points at the running client's evidence directory.
[VMC-003b](tickets/done/VMC-003b.md) and [VMC-003e](tickets/done/VMC-003e.md) have the history.
