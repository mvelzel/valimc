# Block transformers of a data pack on the block-update engine (VMC-008c6, `rules::transform`)
# against `TransformOracle`: what each leaves in the cells, whether it did anything, and its
# particles.
alias Valimc.Blocks.Transformers
alias Valimc.Data.{Registries, Tags}

[scenes, world] = System.argv()
Tags.publish(Tags.prepare(Valimc.Commands.Datapacks.tags_at_start!(world)))
rules = Valimc.World.BlockRules.native()
at = {131, 70, 3}

wrong =
  for scene <- JSON.decode!(File.read!(scenes))["scenes"],
      cells = Map.new(scene["cells"], fn [x, y, z, state] -> {{x, y, z}, state} end),
      tool = Registries.id("minecraft:block_transformer", scene["transformer"]),
      {x, y, z} = at,
      {:ok, ticks} =
        Valimc.Native.growth_scene(
          rules,
          for({{x, y, z}, state} <- cells, do: {x, y, z, state}),
          [{0, 3, x, y, z, tool * 6 + scene["face"]}],
          1,
          scene["seed"],
          15,
          0,
          false,
          false
        ),
      {_, changes, _, [result]} = List.keyfind(ticks, 0, 0),
      ours =
        {Enum.sort(changes), result > 0,
         if(result > 0, do: Transformers.entry(tool, result - 1).particle, else: 0)},
      written =
        Enum.reduce(scene["writes"], cells, fn [x, y, z, s], c -> Map.put(c, {x, y, z}, s) end),
      vanilla = for({{x, y, z} = cell, s} <- written, s != (cells[cell] || 0), do: {x, y, z, s}),
      vanilla = {Enum.sort(vanilla), scene["used"], scene["particle"]},
      ours != vanilla,
      do: {scene, vanilla, ours}

for {scene, vanilla, ours} <- Enum.take(wrong, 5) do
  state = Enum.find_value(scene["cells"], fn [x, y, z, s] -> {x, y, z} == at && s end)
  IO.puts("#{scene["transformer"]} on #{state} from #{scene["face"]}")
  IO.puts("  vanilla #{inspect(vanilla)}\n  ours    #{inspect(ours)}")
end

if wrong != [], do: raise("#{length(wrong)} uses differ from vanilla's")
IO.puts("PASS: block transformers of a pack change blocks as vanilla's do")
