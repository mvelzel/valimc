# ValiMC

A Minecraft Java **26.3 / protocol 777** server written in Elixir/OTP.
The goal is full vanilla compatibility. Today it generates vanilla worlds and
plays survival from the first night to the Ender Dragon. No fastest-server claim
is made.

## Run

```sh
asdf install
mix deps.get
mix run --no-halt
```

Join `localhost:25565` with Java 26.3. The default is loopback/offline mode.
Elixir 1.20.4 and OTP 29.1.1 are pinned in `.tool-versions`. Building also needs
Rust 1.99+ (rustup's stable toolchain): `mix deps.get && mix compile` builds the `native/` crates
(chunk section storage) through Rustler, a build-time Hex dependency. The built-in
profiler uses Phoenix LiveView with Bandit for local HTTP/WebSockets. Java 25 is
used only by development reference tools; the server has no JVM dependency.

It has vanilla generation of the overworld, the Nether and the End, every mob, combat,
redstone, fluids, farming, enchanting, brewing, trading, raids, vehicles, taming,
weather, maps, advancements, the wither, the warden and the dragon fight, checked
against the vanilla server. The recipe book, fishing, some work blocks and signed chat
are still missing; see
[compatibility](docs/compatibility.md).

## Develop

Start with [current work](docs/roadmap.md), then the relevant ticket.
[AGENTS.md](AGENTS.md) defines the workflow; [development](docs/development.md)
explains targeted checks and delegated Minecraft validation.

- [Configuration](docs/configuration.md)
- [Profiling while playing](docs/profiling.md) with the built-in `/spark` commands
- [Ubuntu hosting](docs/hosting.md), server terminal and diagnostic access over SSH
- [Ownership and architecture](docs/architecture.md)
- [Reference research](docs/research.md) and [measurements](docs/performance.md)
- [Feature backlog](docs/backlog.md); `python3 scripts/tickets.py` lists the open tickets

The Elixir code is original. Reference checkouts, Mojang jars/assets/decompiled
source and private test data stay ignored and are not bundled in the runtime.
