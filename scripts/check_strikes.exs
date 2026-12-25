# Differential check of where a thunder roll's bolt falls (VMC-039d, `Valimc.World.Lightning`)
# against StormOracle's strikes: from the level random's state after its roll and the column it
# drew, the target (a lightning rod, a living entity under the sky or the ground), whether it
# rains there, whether the bolt is a skeleton trap's, and the random's state after.
import Bitwise
alias Valimc.Data.{BlockFacts, JavaRandom}
alias Valimc.Living.LocalDifficulty
alias Valimc.World.{Climate, Lightning, Pois}

[filename] = System.argv()
%{"cases" => cases} = JSON.decode!(File.read!(filename))
{bottom, height} = Valimc.World.Dimension.bounds(:overworld)

compare = fn scene ->
  cells = Map.new(scene["cells"], fn [x, y, z, state] -> {{x, y, z}, state} end)
  columns = Enum.group_by(cells, fn {{x, _, z}, _} -> {x, z} end)

  # One over the highest cell of a column that is `kind`.
  top = fn x, z, kind? ->
    for({{_, y, _}, state} <- Map.get(columns, {x, z}, []), kind?.(state), do: y + 1)
    |> Enum.max(fn -> bottom end)
  end

  # Stone, glass and rods: all block motion, stone alone the light.
  ground = &top.(&1, &2, fn _ -> true end)
  sky = &top.(&1, &2, fn state -> BlockFacts.flag?(state, :solid_render) end)
  biome = Valimc.Protocol.Data.registry_id("minecraft:worldgen/biome", scene["biome"])
  # A rod that draws bolts is one by its point of interest, whatever is in `#lightning_rods`.
  rods =
    for {position, state} <- cells,
        Pois.of_state(state) == "minecraft:lightning_rod",
        do: position

  rods = Enum.sort_by(rods, fn {x, y, z} -> {x >>> 4, z >>> 4, y >>> 4, y, z, x} end)

  # The roll, then the chunk's position generator.
  {0, random} = JavaRandom.next_int(JavaRandom.new(scene["seed"]), 100_000)
  value = (scene["positions"] * 3 + 1_013_904_223) >>> 2
  column_x = scene["chunk_x"] * 16 + (value &&& 15)
  column_z = scene["chunk_z"] * 16 + (value >>> 8 &&& 15)

  level = %{
    bottom: bottom,
    top: bottom + height - 1,
    ground: ground.(column_x, column_z),
    rods: fn {x, y, z} ->
      Enum.filter(rods, fn {rx, ry, rz} ->
        (rx - x) ** 2 + (ry - y) ** 2 + (rz - z) ** 2 <= 128 * 128
      end)
    end,
    tops?: fn {x, y, z} ->
      not Enum.any?(cells, fn {{cx, cy, cz}, _} -> cx == x and cz == z and cy > y end)
    end,
    living:
      for(
        [x, y, z, true] <- scene["living"],
        do: {{x, y, z}, {x - 0.3, y, z - 0.3, x + 0.3, y + 1.8, z + 0.3}}
      ),
    sees_sky?: fn {x, y, z} -> y >= sky.(x, z) end,
    rains?: fn {x, y, z} = position ->
      y >= sky.(x, z) and y >= ground.(x, z) and
        Climate.precipitation(biome, position, 63) == :rain
    end,
    rod?: &Lightning.rod?(cells[&1]),
    spawn_mobs: scene["spawn_mobs"],
    difficulty: fn _position ->
      LocalDifficulty.new(
        String.to_existing_atom(scene["difficulty"]),
        scene["ticks"],
        0,
        scene["moon"]
      )
    end
  }

  {bolt, trap, random} =
    case Lightning.target({column_x, column_z}, random, level) do
      {nil, random} ->
        {nil, nil, random}

      {{x, y, z} = position, random} ->
        {trap, random} = Lightning.trap?(position, random, level)
        {[x + 0.5, y * 1.0, z + 0.5], trap, random}
    end

  ours = {bolt, trap, Integer.to_string(random)}
  vanilla = {scene["bolt"], scene["trap"], scene["random"]}
  if ours == vanilla, do: :ok, else: {vanilla, ours}
end

wrong =
  for {scene, i} <- Enum.with_index(cases),
      {vanilla, ours} <- [compare.(scene)],
      do: {i, vanilla, ours}

unless wrong == [] do
  [{i, vanilla, ours} | _] = wrong

  IO.puts(
    "#{length(wrong)} of #{length(cases)} strikes differ; first #{i}: #{inspect(vanilla)}, ours #{inspect(ours)}"
  )

  System.halt(1)
end

IO.puts("PASS: #{length(cases)} thunder strikes fall where vanilla's do.")
