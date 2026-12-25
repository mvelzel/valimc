import Config

# Benchmarks: `MIX_ENV=bench mix run bench/…` runs the dev configuration with the
# NIF built by the full release profile, as releases are, in `_build/bench`.
import_config "dev.exs"

# Without players too the world goes on.
config :valimc, pause_when_empty_seconds: 0
