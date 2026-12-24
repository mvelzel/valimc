# Projectile ticks through air (VMC-097h): microseconds per flight step in the
# kernel (the fastest of 60 rounds), for flights of three speeds in a loaded region.
#
#   MIX_ENV=bench python3 scripts/heavy.py mix run --no-start bench/projectiles.exs
alias Valimc.Entity.Projectile
alias Valimc.Physics.Kernel
alias Valimc.World

Application.put_env(:valimc, :port, 0)
Application.put_env(:valimc, :world_path, nil)
{:ok, _} = Application.ensure_all_started(:valimc)
{:ok, _} = World.owner(Valimc.Data.Grid.section(:overworld, {870, 870}, :section))

inputs = fn speed ->
  for n <- 0..63 do
    arrow = %{Projectile.new("minecraft:arrow", nil) | velocity: {speed, 0.0, speed / 3}}
    position = {870 * 128 + 20.5 + rem(n, 8) * 8, 80.0 + div(n, 8), 870 * 128 + 40.5}
    Projectile.input(arrow, position, {0.5, 0.5, 0.5})
  end
end

for speed <- [0.5, 1.5, 3.0] do
  batch = inputs.(speed)

  run = fn ->
    {:ok, _} = Kernel.projectiles(Valimc.World.View.new(), batch, [], nil)
  end

  for _ <- 1..200, do: run.()

  times =
    for _ <- 1..60 do
      {us, _} = :timer.tc(fn -> for _ <- 1..200, do: run.() end)
      us / 200 / 64
    end

  IO.puts("speed #{speed}: #{Float.round(Enum.min(times), 3)} µs per step")
end
