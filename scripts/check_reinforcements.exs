# Vanilla's reinforcement calls (ReinforcementOracle, VMC-097j) against
# `spawning::reinforce`: per hurt the same block (or none) from the same
# chance, the hurt mob's random and the level's where vanilla leaves them.
# The charges vanilla leaves on both are what the group's spawning gives.
alias Valimc.Data.{EntityTypes, Float32}
alias Valimc.Protocol.Data

[path] = System.argv()
Valimc.World.Spawning.install!()
cases = :json.decode(File.read!(path))["cases"]
callee = -Float32.round(0.05)

{hurts, came} =
  for c <- cases, run <- c["runs"], reduce: {0, 0} do
    {hurts, came} ->
      [chance, own, own_after, level, level_after, at, charge, spent] = run
      biome = Data.registry_id("minecraft:worldgen/biome", c["biome"])
      kind = EntityTypes.id(c["type"])
      caller = List.to_tuple(c["at"])

      scene = Map.delete(c, "runs")
      randoms = {own, level}

      {:ok, got} =
        Valimc.Native.spawn_reinforcement_scene(scene, biome, kind, caller, chance * 1.0, randoms)

      want = {if(at != :null, do: List.to_tuple(at)), own_after, level_after}

      if got != want,
        do: raise("#{c["name"]} from #{own}: #{inspect(got)}, vanilla #{inspect(want)}")

      if at != :null and (charge != callee or spent not in [-0.05, -0.1]),
        do: raise("#{c["name"]}: vanilla's charges are #{inspect({charge, spent})}")

      {hurts + 1, came + if(at == :null, do: 0, else: 1)}
  end

if came < 200, do: raise("Too few came: #{came}")
IO.puts("PASS: #{hurts} hurts of zombies call others as vanilla's (#{came} came).")
