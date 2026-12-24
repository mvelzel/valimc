# VMC-088: `mob_section_tick`'s time per call by scene and mob count, over
# resident state as a group owner runs it (nine published regions around the
# origin, one player, the mobs' ageing outside the timing). Every random is
# seeded, so two builds that play the same game print the same digest: a
# matched comparison runs the two builds in turn on the same arguments and
# checks that their digests agree.
#
#   MIX_ENV=bench mix run --no-start bench/mob_section.exs SCENE MOBS TICKS [OUTPUT]
#
# Scenes, all in section {0, 0}: `village` (forty houses with a door, bed and
# job site each, four bells; villagers and golems through the hours of
# idling, work, meeting and rest), `outskirts` (the same village, its mobs
# four sections away from it), `herd` (animals on plains), `night` (hostile
# mobs with a player in reach) and `mixed` (animals, hostiles and fish-free
# plains mobs). `raw_us` in the output holds every call.
alias Valimc.Data.{Blocks, Grid, JavaRandom}
alias Valimc.Entity.{Body, Store}
alias Valimc.Native

[scene, mobs, ticks | rest] = System.argv()
{mobs, ticks} = {String.to_integer(mobs), String.to_integer(ticks)}
true = scene in ~w(village outskirts herd night mixed)

Valimc.Entity.MobFacts.install!()
Valimc.Data.BlockFacts.install!()
size = Grid.region_size()
state = &Blocks.default_state/1

layers =
  for y <- -64..319, into: <<>> do
    s =
      cond do
        y == -64 -> state.("bedrock")
        y < 60 -> state.("stone")
        y < 63 -> state.("dirt")
        y == 63 -> state.("grass_block")
        true -> state.("air")
      end

    <<s::16>>
  end

jobs = ~w(composter fletching_table cartography_table smithing_table stonecutter loom cauldron
          smoker blast_furnace brewing_stand lectern)

# Forty houses on a grid of eight by five, eight blocks apart: 5 x 5 plank
# boxes with a door to the south, a bed inside and a job site beside the door.
houses = for i <- 0..7, k <- 0..4, do: {6 + i * 8, 6 + k * 9}

village =
  if scene in ["village", "outskirts"] do
    planks = state.("oak_planks")

    houses
    |> Enum.with_index()
    |> Enum.flat_map(fn {{cx, cz}, n} ->
      walls =
        for x <- (cx - 2)..(cx + 2),
            z <- (cz - 2)..(cz + 2),
            y <- 64..67,
            y == 67 or abs(x - cx) == 2 or abs(z - cz) == 2,
            {x, z} != {cx, cz + 2} or y > 65,
            do: {{x, y, z}, planks}

      door =
        for {half, y} <- [{"lower", 64}, {"upper", 65}],
            do:
              {{cx, y, cz + 2}, Blocks.state("oak_door", %{"facing" => "south", "half" => half})}

      job = Enum.at(jobs, rem(n, length(jobs)))

      walls ++
        door ++
        [
          {{cx - 1, 64, cz}, Blocks.state("red_bed", %{"facing" => "east", "part" => "foot"})},
          {{cx, 64, cz}, Blocks.state("red_bed", %{"facing" => "east", "part" => "head"})},
          {{cx + 1, 64, cz + 3}, state.(job)}
        ]
    end)
    |> Kernel.++(
      for {x, z} <- [{10, 10}, {34, 19}, {50, 28}, {26, 37}],
          do: {{x, 64, z}, Blocks.state("bell", %{"attachment" => "floor", "facing" => "north"})}
    )
    |> Map.new()
  else
    %{}
  end

regions =
  for rx <- -1..1, rz <- -1..1 do
    {:ok, ref} = Native.region_new(rx * size, rz * size, size, layers, 1_073_741_824)
    :ok = Native.light_init(ref, [])

    if {rx, rz} == {0, 0} do
      village
      |> Enum.sort()
      |> Enum.chunk_every(500)
      |> Enum.each(fn cells ->
        packed = for {{x, y, z}, s} <- cells, into: <<>>, do: <<x::32, y::32, z::32, s::32>>
        :ok = Native.set_blocks(ref, packed)
      end)
    end

    chunks = for x <- 0..(size - 1), z <- 0..(size - 1), do: {rx * size + x, rz * size + z, nil}
    {:ok, _} = Native.snapshot_publish(ref, chunks, 1)
    {rx, rz, ref}
  end

native = Native.mob_section_new(0, 0)

# Villagers thirteen to a golem; each other scene's types in turn.
types =
  case scene do
    s when s in ["village", "outskirts"] ->
      List.duplicate("minecraft:villager", 13) ++ ["minecraft:iron_golem"]

    "herd" ->
      ~w(minecraft:cow minecraft:sheep minecraft:pig minecraft:chicken minecraft:horse)

    "night" ->
      ~w(minecraft:zombie minecraft:skeleton minecraft:creeper minecraft:spider)

    "mixed" ->
      ~w(minecraft:cow minecraft:zombie minecraft:sheep minecraft:skeleton minecraft:chicken
         minecraft:creeper minecraft:wolf minecraft:pig)
  end

place = fn n ->
  case scene do
    # In the lanes between the houses.
    "village" -> {2.5 + rem(n, 8) * 8, 10.5 + rem(div(n, 8), 5) * 9 + div(n, 40) * 0.7}
    "outskirts" -> {116.5 + rem(n, 8) * 1.2, 84.5 + div(n, 8) * 1.2}
    _ -> {8.5 + rem(n * 37, 112), 8.5 + rem(n * 59, 112)}
  end
end

entries =
  for n <- 0..(mobs - 1) do
    type = Enum.at(types, rem(n, length(types)))
    {:ok, body} = Body.new(type)
    {x, z} = place.(n)
    mob = %{body.mob | ai: %{random: JavaRandom.new(1000 + n)}}

    # A fresh chicken draws its egg timer.
    body =
      if Map.has_key?(body.data, :egg_time),
        do: put_in(body.data.egg_time, 6000 + n),
        else: body

    record = Store.body_record(%{body | mob: mob}, <<n + 1::64, 7::64>>, {x, 64.0, z})
    {n + 1, record}
  end

{:ok, _} = Native.mob_section_insert(native, entries, false)

player = %{
  kind: :player,
  uuid: <<1::64, 1::64>>,
  id: 100_000,
  x: 64.5,
  y: 64.0,
  z: 64.5,
  yaw: 0.0,
  pitch: 0.0,
  eye: Valimc.Data.Float32.round(1.62),
  width: Valimc.Data.Float32.round(0.6),
  height: Valimc.Data.Float32.round(1.8),
  mode: if(scene == "night", do: :survival, else: :creative),
  invulnerable: false,
  alive: true,
  crouching: false,
  swimming: false,
  invisible: false,
  armor_cover: 0.0,
  effects: [],
  equipment: %{mainhand: nil, offhand: nil, head: nil}
}

world = Native.mob_world_new()

:ok =
  Native.mob_world_set(world, %{
    players: [player],
    sections: for({x, z, ref} <- regions, do: {x, z, ref, if({x, z} == {0, 0}, do: native)})
  })

# The village's hours: idle, work, meet, rest.
hours = if scene in ["village", "outskirts"], do: [1000, 3000, 9500, 13_000], else: [1000]
hours = if scene in ["night", "mixed"], do: [18_000], else: hours
span = max(1, div(ticks, length(hours)))

level = fn t ->
  day = Enum.at(hours, min(div(t, span), length(hours) - 1)) + rem(t, span)
  darken = Valimc.World.Spawning.darken("minecraft:overworld", day, 0.0, 0.0)

  %{
    time: 100 + t,
    day: day,
    difficulty: :normal,
    darken: darken,
    bright: darken < 4,
    fixed_time: false,
    monsters_burn: false,
    halloween: false,
    mob_griefing: true,
    mob_drops: true,
    entity_drops: true,
    universal_anger: false,
    forgive_dead_players: true,
    goals: true,
    min_y: -64,
    max_y: 319,
    sea_level: 63,
    border: nil,
    knots: [],
    wet: false,
    zoom_seed: 0,
    dimension: :overworld,
    ears: [{player.x, player.y, player.z}]
  }
end

# Sound seeds are the only draws without a seed of their own; they are the
# integers of sound events, left out of the digest with the events' terms.
full = Bitwise.bsl(1, 64) - 1
budget = for x <- 0..7, z <- 0..7, do: {{x, z}, 1}
extra = %{items: [], units: mobs}

{samples, _, digest, changed} =
  Enum.reduce(0..(ticks - 1), {[], JavaRandom.new(7), <<>>, 0}, fn t, {acc, random, digest, n} ->
    [] = Native.mob_world_set(world, %{level: level.(t)})
    _ = Native.mob_section_age_tick(native, 100 + t, budget, -64.0)
    started = System.monotonic_time(:nanosecond)

    {random, moved, changes, _cues, _visited} =
      Native.mob_section_tick(native, {:world, world}, 100 + t, full, random, extra)

    took = System.monotonic_time(:nanosecond) - started

    rows =
      for {id, row, _, effects, outside} <- changes,
          do: {id, row, length(effects), outside}

    rows = :erlang.term_to_binary(rows, [:deterministic])
    digest = :crypto.hash(:sha256, [digest, <<random::64>>, moved, rows])
    {[took / 1000 | acc], random, digest, n + length(changes)}
  end)

records = Native.mob_section_records(native, :all)
digest = :crypto.hash(:sha256, [digest, :erlang.term_to_binary(records, [:deterministic])])
samples = Enum.reverse(samples)
warm = Enum.drop(samples, min(20, div(ticks, 4)))
sorted = Enum.sort(warm)

at = fn q ->
  Float.round(Enum.at(sorted, min(length(sorted) - 1, floor(length(sorted) * q))), 1)
end

{uptime, 0} = System.cmd("uptime", [])

result = %{
  scene: scene,
  mobs: mobs,
  ticks: ticks,
  mean_us: Float.round(Enum.sum(warm) / length(warm), 1),
  p50_us: at.(0.5),
  p95_us: at.(0.95),
  p99_us: at.(0.99),
  max_us: Float.round(List.last(sorted), 1),
  changes_per_tick: Float.round(changed / ticks, 1),
  digest: digest |> Base.encode16(case: :lower) |> binary_part(0, 16),
  load: uptime |> String.split("averages: ") |> List.last() |> String.trim()
}

IO.puts(JSON.encode!(result))

with [output | _] <- rest do
  File.write!(output, JSON.encode!(Map.put(result, :raw_us, samples)) <> "\n", [:append])
end
