# Differential check of water and lava (VMC-031a, `valimc_core::rules::fluid` and `bubble` run
# by the live block-update engine) against FluidOracle's scenes: per game tick, the cells whose
# state changed (flow, mixing, bubble columns, lava's fires), the level events (fizzes, broken
# blocks) and each bucket's outcome. The scenes
# straddle chunk and section lines; the engine reads the four section stores as one group's.
# FireOracle's scenes (VMC-031c, `rules::burn`) replay the same way, lit and with the level
# around them: whole fires with their weather, biomes, difficulty and player. So do
# StormOracle's (VMC-039d, `rules::storm`): rain and snow on every chunk, thunder's rolls, and
# lightning bolts, which `Valimc.Entity.LightningBolt` ticks as the live section does; and
# WildOracle's (VMC-031d, `rules::wild` and `rules::dripstone`), with the sounds they play, and
# VibrationOracle's caves (VMC-051e, `rules::sculk`), whose catalysts spread sculk.
[filename] = System.argv()
facts = JSON.decode!(File.read!(filename))
rules = Valimc.World.BlockRules.native()
ticks = Map.get(facts, "ticks", 320)

sound_ids = JSON.decode!(File.read!("priv/physics/redstone.json"))["sound_ids"]
sound = &Map.fetch!(sound_ids, Valimc.Blocks.Redstone.sound(&1))

alias Valimc.Blocks.Fluids
alias Valimc.Entity.LightningBolt
alias Valimc.World.Attributes

# The block actions of a scene's bolt from the tick it falls, and when it hits what is around it.
bolt = fn t, [x, y, z, seed, visual], scene ->
  position = {x + 0.5, y * 1.0, z + 0.5}
  data = %{LightningBolt.data(Valimc.Data.JavaRandom.new(seed)) | visual: visual == 1}
  spreads? = LightningBolt.spreads?(position, scene["radius"], [List.to_tuple(scene["player"])])

  Stream.unfold({t, data}, fn
    {_, nil} ->
      nil

    {t, data} ->
      {data, actions, hits?} =
        LightningBolt.tick(data, position, spreads?, scene["difficulty"] >= 2)

      {{t, actions, hits?}, {t + 1, data}}
  end)
  |> Enum.to_list()
end

compare = fn scene ->
  cells = Map.new(scene["cells"], fn [x, y, z, s] -> {{x, y, z}, s} end)

  # Bolts tick in the order they fell.
  bolts =
    for %{"t" => t, "actions" => actions} <- scene["steps"],
        ["bolt" | [x, y, z | _] = bolt_action] <- actions,
        do: {{x, y, z}, bolt.(t, bolt_action, scene)}

  struck =
    for {_, ticks} <- bolts, {t, actions, _} <- ticks, {kind, {x, y, z}} <- actions do
      {t, if(kind == :spark, do: 5, else: 6), x, y, z, 0}
    end

  hits =
    for {{x, y, z}, ticks} <- bolts, {t, _, true} <- ticks, reduce: %{} do
      acc -> Map.update(acc, t, [{x, y, z, -3, 0}], &[{x, y, z, -3, 0} | &1])
    end

  actions =
    for %{"t" => t, "actions" => actions} <- scene["steps"],
        [kind | _] = action when kind != "bolt" <- actions,
        kind != "step" or
          not Valimc.Data.EntityTypes.tag?("armor_stand", "does_not_break_brittle_ice") do
      case action do
        ["set", x, y, z, s] -> {t, 0, x, y, z, s}
        ["empty", x, y, z, fluid] -> {t, 1, x, y, z, fluid}
        ["pickup", x, y, z] -> {t, 2, x, y, z, 0}
        ["rain", rain] -> {t, 4, 0, 0, 0, rain}
        ["random", x, y, z] -> {t, 3, x, y, z, 0}
        ["blossoms", open] -> {t, 7, 0, 0, 0, open}
        ["hit", x, y, z] -> {t, 8, x, y, z, 0}
        ["heart", x, y, z, held] -> {t, 12, x, y, z, held}
        ["resin", x, y, z, _] -> {t, 13, x, y, z, 0}
        ["step", x, y, z] -> {t, 14, x, y, z, 0}
        ["stand", x, y, z] -> {t, 9, x, y, z, 0}
        ["charge", x, y, z, amount, catalyst] -> {t, 11, x, y, z, catalyst * 4096 + amount}
      end
    end

  catalysts = for [x, y, z] <- Map.get(scene, "catalysts", []), do: {0, 10, x, y, z, 0}
  actions = Enum.sort_by(catalysts ++ actions ++ struck, &elem(&1, 0))

  {:ok, dimension} = Valimc.World.Dimension.parse(scene["dimension"])

  options =
    Fluids.options(
      Attributes.fast_lava?(dimension),
      scene["water_conversion"],
      scene["lava_conversion"]
    ) + if(scene["tnt_explodes"], do: 8, else: 0)

  attributes =
    Attributes.for_blocks(dimension, %{clocks: %{}, rain: 0.0, thunder: 0.0})
    |> Map.take([:water_evaporates, :fire_burnout])

  biome = &Valimc.Protocol.Data.registry_id("minecraft:worldgen/biome", &1)

  {level, biomes} =
    case scene do
      %{"biomes" => [west, east]} ->
        {%{
           raining: scene["raining"],
           thundering: scene["thundering"] == true,
           snow_height: Map.get(scene, "snow_height", 1),
           difficulty: scene["difficulty"],
           dimension: dimension,
           fire_radius: scene["radius"],
           spread_vines: Map.get(scene, "spread_vines", true),
           players: [List.to_tuple(scene["player"])],
           attributes: attributes
         }, {biome.(west), biome.(east)}}

      _ ->
        {%{fire_radius: if(scene["fire_spread"], do: -1, else: 0), attributes: attributes}, nil}
    end

  {:ok, ours} =
    Valimc.Native.fluid_scene(
      rules,
      for({{x, y, z}, s} <- cells, do: {x, y, z, s}),
      actions,
      ticks,
      scene["seed"],
      {options, Valimc.World.BlockRules.level(level), biomes,
       scene["positions"] && {scene["positions"], scene["random_tick_speed"]}}
    )

  ours = Map.new(ours, fn {t, changes, events, results} -> {t, {changes, events, results}} end)

  # Vanilla's writes folded into per-tick changes against the scene's cells.
  {vanilla, _} =
    Enum.map_reduce(scene["steps"], cells, fn step, cells ->
      after_tick =
        Enum.reduce(step["writes"], cells, fn [x, y, z, s], acc -> Map.put(acc, {x, y, z}, s) end)

      changes =
        for [x, y, z, _] <- Enum.uniq(step["writes"]),
            Map.get(after_tick, {x, y, z}, 0) != Map.get(cells, {x, y, z}, 0),
            uniq: true,
            do: {x, y, z, Map.fetch!(after_tick, {x, y, z})}

      results =
        Enum.zip_with(
          step["items"],
          Enum.filter(step["actions"], &(hd(&1) in ["empty", "pickup"])),
          fn
            item, ["pickup" | _] -> item
            done, ["empty" | _] -> done
          end
        )

      {{step["t"],
        {Enum.sort(changes), Enum.sort(Enum.map(step["events"], &List.to_tuple/1)), results}},
       after_tick}
    end)

  vanilla = Map.new(vanilla, fn {t, v} -> {t, v} end)

  # Pickup items are compared by name.
  ours =
    Map.new(ours, fn {t, {changes, events, results}} ->
      kinds =
        for %{"t" => ^t, "actions" => a} <- scene["steps"],
            action <- a,
            hd(action) in ["empty", "pickup"],
            do: hd(action)

      results =
        Enum.zip_with(results, kinds, fn
          0, "pickup" -> ""
          r, "pickup" -> Fluids.pickup_item(r)
          r, "empty" -> if(r == 0, do: 0, else: 1)
        end)

      # Of these only the wild scenes list the sounds.
      events =
        for event <- events ++ Map.get(hits, t, []),
            elem(event, 3) != -6 or is_map_key(scene, "spread_vines") do
          case event do
            {x, y, z, -6, index} -> {x, y, z, -6, sound.(index)}
            event -> event
          end
        end

      {t, {changes, Enum.sort(events), results}}
    end)

  # A tick in which nothing but a bolt's hit happened.
  ours =
    Enum.reduce(hits, ours, fn {t, events}, acc ->
      Map.put_new(acc, t, {[], Enum.sort(events), []})
    end)

  empty = {[], [], []}
  ours = Map.reject(ours, fn {_, change} -> change == empty end)

  0..(ticks - 1)
  |> Enum.find(fn t -> Map.get(vanilla, t, empty) != Map.get(ours, t, empty) end)
  |> case do
    nil -> :ok
    t -> {:mismatch, t, Map.get(vanilla, t, empty), Map.get(ours, t, empty)}
  end
end

results =
  facts["scenes"]
  |> Enum.with_index()
  |> Task.async_stream(fn {scene, i} -> {i, compare.(scene)} end,
    timeout: :infinity,
    ordered: true
  )
  |> Enum.map(fn {:ok, result} -> result end)

mismatches = for {i, {:mismatch, t, vanilla, ours}} <- results, do: {i, t, vanilla, ours}

unless mismatches == [] do
  [{scene, t, vanilla, ours} | _] = mismatches
  {vc, ve, vr} = vanilla
  {oc, oe, or_} = ours

  IO.puts("""
  #{length(mismatches)} of #{length(results)} scenes differ; first: scene #{scene}, tick #{t}
    changes only vanilla: #{inspect(vc -- oc, limit: 60)}
    changes only ours:    #{inspect(oc -- vc, limit: 60)}
    events vanilla: #{inspect(ve, limit: 30)}
    events ours:    #{inspect(oe, limit: 30)}
    results vanilla: #{inspect(vr)} ours: #{inspect(or_)}\
  """)

  for {scene, t, _, _} <- tl(mismatches), do: IO.puts("  also scene #{scene}, tick #{t}")
  System.halt(1)
end

writes =
  facts["scenes"] |> Enum.flat_map(& &1["steps"]) |> Enum.map(&length(&1["writes"])) |> Enum.sum()

IO.puts(
  "PASS: #{length(results)} vanilla scenes of #{ticks} ticks (#{writes} writes) flow, mix, burn " <>
    "and take buckets as the block-update engine does, across section lines."
)
