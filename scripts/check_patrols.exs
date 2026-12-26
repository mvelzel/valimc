# Vanilla's patrol spawner (PatrolOracle, VMC-044d6) against
# `Valimc.World.PatrolSpawner`: per case and seed one due tick from the same
# level random gives the same countdown, the random where vanilla leaves it
# and the same pillagers at the same blocks, the first leading. Vanilla's
# pillagers also show what their patrol spawn finishes as (each patrols, the
# leader wears the banner and targets a spot near the origin), which the
# raider's finalize does here (`raider::finalize`).
alias Valimc.Data.EntityTypes
alias Valimc.Living.LocalDifficulty
alias Valimc.Protocol.Data
alias Valimc.World.{Attributes, PatrolSpawner, Pois}

[path] = System.argv()
Valimc.World.Spawning.install!()
cases = :json.decode(File.read!(path))["cases"]
pillager = EntityTypes.id("minecraft:pillager")
levels = {:peaceful, :easy, :normal, :hard}

{runs, pillagers} =
  for c <- cases, reduce: {0, 0} do
    {runs, pillagers} ->
      biome = Data.registry_id("minecraft:worldgen/biome", c["biome"])
      bells = MapSet.new(c["bells"], &List.to_tuple/1)

      world = %{
        read: fn pos -> if MapSet.member?(bells, pos), do: c["bell_state"] end,
        pois: Map.new(bells, &{&1, 1})
      }

      clock = %{clocks: %{"minecraft:overworld" => c["clock"]}, rain: 0.0, thunder: 0.0}
      here = &Attributes.value_in("minecraft:overworld", &1, biome, clock)
      moon = LocalDifficulty.moon_brightness(here.("minecraft:visual/moon_phase"))

      context = %{
        enemies: c["difficulty"] != 0,
        rule: true,
        players: for([x, y, z, s] <- c["players"], do: {x, y, z, s != 0, false}),
        darken: c["darken"],
        allowed?: fn _spot -> here.("minecraft:gameplay/can_pillager_patrol_spawn") end,
        difficulty: fn _spot ->
          LocalDifficulty.new(elem(levels, c["difficulty"]), c["clock"], 0, moon)
        end,
        village?: &(Pois.sections_to_village(world, Pois.section(&1)) <= 2),
        place: fn spot, size, random ->
          {:ok, result} = Valimc.Native.spawn_patrol_scene(c, biome, pillager, spot, size, random)
          result
        end
      }

      Enum.reduce(c["runs"], {runs, pillagers}, fn [start, after_, countdown, want], {r, p} ->
        {got_countdown, got_random, got} = PatrolSpawner.decide(1, start, context)
        want_blocks = for [x, y, z | _] <- want, do: {x, y, z}

        if {got_countdown, got_random, got} != {countdown, after_, want_blocks},
          do:
            raise(
              "#{c["name"]} from #{start}: #{inspect({got_countdown, got_random, got})}, vanilla #{inspect({countdown, after_, want_blocks})}"
            )

        for {[_, _, _, leader, patrolling, captain, target], i} <- Enum.with_index(want) do
          unless leader == (i == 0) and patrolling and captain == leader and target,
            do: raise("#{c["name"]} from #{start}: vanilla's pillager #{i} is #{inspect(want)}")
        end

        {r + 1, p + length(want)}
      end)
  end

IO.puts(
  "PASS: #{runs} patrol spawner ticks in #{length(cases)} cases equal vanilla's (#{pillagers} pillagers)."
)
