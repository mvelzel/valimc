# One vanilla tame animal (TameOracle: VMC-043g, VMC-043h) or sulfur cube (VMC-043m6) at
# a time against ours: what a
# player's hand does to it (`mob_section_interact`), what a hit does
# (`mob_section_hurt`), and packs finishing their spawn as one group
# (`mob_oracle_ai_finalize`). Its data, health, armour, sounds, events and
# randoms must equal vanilla's.
alias Valimc.Entity.{Body, Store}
alias Valimc.Living.DamageSource
alias Valimc.Native

Code.require_file("tame_records.exs", __DIR__)

[path] = System.argv()
Valimc.Entity.MobFacts.install!()
rows = JSON.decode!(File.read!(path))
at = {0.5, 64.0, 0.5}

float = fn bits ->
  <<v::float-32>> = <<bits::signed-32>>
  v * 1.0
end

bits = fn v ->
  <<b::signed-32>> = <<v::float-32>>
  b
end

double = fn hex ->
  <<v::float-64>> = Base.decode16!(hex, case: :lower)
  v
end

names =
  for file <- ~w(ai_facts animal_facts),
      {name, id} <- JSON.decode!(File.read!("priv/registry/#{file}.json"))["sounds"],
      into: %{},
      do: {id, name}

name = &Map.get(names, &1, &1)

heard = fn events ->
  for event <- events,
      out <-
        (case event do
           {:sound, s, _, volume, pitch} -> [{name.(s), bits.(volume), bits.(pitch)}]
           {:sound, s, _, volume, pitch, _} -> [{name.(s), bits.(volume), bits.(pitch)}]
           {:event, n} -> [{:event, n}]
           _ -> []
         end),
      do: out
end

wanted = fn sounds ->
  for s <- sounds,
      do: if(s["event"], do: {:event, s["event"]}, else: {s["sound"], s["volume"], s["pitch"]})
end

# An animal of a row in a section of its own.
animal = fn %{"type" => type, "before" => before} ->
  {:ok, body} = Body.new(type)
  body = TameRecords.put(body, before["data"], before["health"] * 1.0)
  body = %{body | mob: %{body.mob | ai: %{random: before["seed"]}}}
  section = Native.mob_section_oracle_new()
  record = Store.body_record(body, <<1::64, 100::64>>, at)
  {:ok, _} = Native.mob_section_insert(section, [{1, record}], false)
  if type == "minecraft:sulfur_cube", do: Native.mob_section_oracle_act(section, 1, :held)
  section
end

left = fn section ->
  [record] = Native.mob_section_records(section, [1])
  living = record.mob.living

  %{
    data: TameRecords.data(record),
    health: bits.(living.health.value),
    maximum:
      get_in(record.mob.attributes, ["minecraft:max_health", :base]) ||
        TameRecords.maximum(record.type, false),
    seed: record.mob.ai.random
  }
end

state = fn row ->
  %{
    data: row["data"],
    health: bits.(row["health"]),
    maximum: row["maximum"] * 1.0,
    seed: row["seed"]
  }
end

compare = fn what, want, got ->
  differ = for {k, v} <- want, got[k] != v, do: {k, v, got[k]}

  unless differ == [] do
    raise "#{what}: " <>
            Enum.map_join(differ, "; ", fn {k, v, g} ->
              "#{k} vanilla #{inspect(v)} ours #{inspect(g)}"
            end)
  end
end

# ## Hands

# A stack with `k` fewer.
less = fn row, k ->
  if row["count"] == k,
    do: {"minecraft:air", 0, 0},
    else: {row["item"], row["count"] - k, row["damage"]}
end

width = Valimc.Data.Float32.round(0.6)
height = Valimc.Data.Float32.round(1.8)
who = {<<1::64, 1::64>>, {1.5, 64.0, 1.5}, 2, width, height}

by = %{
  uuid: <<1::64, 1::64>>,
  entity_id: 2,
  player: true,
  type: "minecraft:player",
  mainhand: nil
}

# A parrot fed a cookie dies of its feeder's attack, which its owner deals.
slain = fn section, events ->
  if :slain in events do
    hit = %{
      source: DamageSource.new(:player_attack),
      amount: 3.4028234663852886e38,
      attacker: by,
      direct: by,
      position: elem(who, 1)
    }

    {:ok, {_, events, _}} = Native.mob_section_hurt(section, 1, hit)
    events
  else
    []
  end
end

for {row, n} <- Enum.with_index(rows["hands"]) do
  section = animal.(row)
  stack = TameRecords.item(row["item"], row["count"], row["damage"])
  infinite = row["mode"] == "creative"

  {taken, hand, swing, events, drops} =
    case Native.mob_section_interact(
           section,
           1,
           stack,
           who,
           {infinite, row["sneaking"], 0.0, true},
           []
         ) do
      {:ok, {{:done, hand, swing, events, others, drops, nil, _, false, false}, _, _}} ->
        # What the player's own client plays, its hand's sound to the others.
        heard =
          if others,
            do: [{:sound, elem(others, 0), nil, elem(others, 2), elem(others, 3)}],
            else: []

        {true, hand, swing, heard ++ events ++ slain.(section, events), drops}

      {:ok, {outcome, _, _}} when outcome in [:pass, :refused] ->
        {false, :keep, false, [], []}
    end

  # What is left of the stack in the player's hand.
  held =
    case hand do
      :keep -> {row["item"], row["count"], row["damage"]}
      # A bowl left behind; the player's session shrinks and fills.
      {:fill, made} -> {Valimc.Protocol.ItemTypes.item(made.item_id)["name"], made.count, 0}
      {:wear, k} when infinite and k > 0 -> {row["item"], row["count"], row["damage"]}
      {:wear, k} -> {row["item"], row["count"], row["damage"] + k}
      {:use, _} when infinite -> {row["item"], row["count"], row["damage"]}
      {_, k} -> less.(row, k)
    end

  dropped =
    for {stack, {x, y, z}, _} <- drops do
      {ax, ay, az} = at

      {Valimc.Protocol.ItemTypes.item(stack.item_id)["name"], TameRecords.worn(stack),
       [ax + x, ay + y, az + z]}
    end

  # What a dead parrot drops is its section's.
  slain? = :slain in events

  got =
    Map.merge(left.(section), %{
      taken: taken,
      held: held,
      swing: swing,
      sounds: heard.(events),
      drops: if(slain?, do: nil, else: dropped)
    })

  want =
    Map.merge(state.(row["after"]), %{
      taken: row["taken"],
      held: {row["left"], row["left_count"], row["left_damage"]},
      swing: row["swing"],
      sounds: wanted.(row["sounds"]),
      drops:
        if(not slain?,
          do:
            for(d <- row["drops"], do: {d["item"], d["damage"], Enum.map(d["position"], double)})
        )
    })

  compare.("hand #{n} (#{inspect(Map.drop(row, ["after", "sounds"]))})", want, got)
end

IO.puts("PASS: #{length(rows["hands"])} hands on tame animals equal vanilla's")

# ## Hits

for {row, n} <- Enum.with_index(rows["hits"]) do
  section = animal.(row)
  by = if row["kind"] == "player_attack", do: by

  hit = %{
    source: DamageSource.new(String.to_atom(row["kind"])),
    amount: float.(row["amount"]),
    attacker: by,
    direct: by,
    position: by && {3.5, 64.0, 2.5}
  }

  vector = &(&1 |> Enum.map(double) |> List.to_tuple())

  hit =
    if by && row["eye"],
      do:
        Map.merge(hit, %{
          position: vector.(row["feet"]),
          aim: {vector.(row["eye"]), {row["yaw"] * 1.0, row["pitch"] * 1.0}, vector.(row["feet"])}
        }),
      else: hit

  {:ok, {outcome, events, _}} = Native.mob_section_hurt(section, 1, hit)

  [%{velocity: motion}] = Native.mob_section_records(section, [1])

  got =
    Map.merge(left.(section), %{hurt: elem(outcome, 0), sounds: heard.(events), motion: motion})

  want =
    Map.merge(state.(row["after"]), %{
      hurt: row["hurt"],
      sounds: wanted.(row["sounds"]),
      motion: if(row["motion"], do: vector.(row["motion"]), else: motion)
    })

  compare.("hit #{n} (#{inspect(Map.drop(row, ["after", "sounds"]))})", want, got)
end

IO.puts("PASS: #{length(rows["hits"])} hits on tame animals equal vanilla's")

# ## Packs

for {pack, n} <- Enum.with_index(rows["packs"]) do
  biome = Valimc.Protocol.Data.registry_id("minecraft:worldgen/biome", pack["biome"])

  entries =
    for {member, i} <- Enum.with_index(pack["members"]) do
      {:ok, body} = Body.spawned(pack["type"], :natural)
      body = %{body | mob: %{body.mob | ai: %{random: member["seed"]}}}
      {0, 0, nil, biome, Store.body_record(body, <<i::128>>, at)}
    end

  {:ok, {made, [level]}} = Native.mob_oracle_ai_finalize(entries, [pack["level_seed"]])

  compare.(
    "pack #{n}'s level",
    %{seed: List.last(pack["members"])["level_seed_after"]},
    %{seed: level}
  )

  for {{record, nil}, member} <- Enum.zip(made, pack["members"]) do
    compare.(
      "pack #{n} of #{pack["type"]} in #{pack["biome"]}",
      %{data: member["data"], sounds: member["sound_variant"], seed: member["seed_after"]},
      %{
        data: TameRecords.data(record),
        sounds: Map.get(record.data, :sound_variant),
        seed: record.mob.ai.random
      }
    )
  end
end

IO.puts("PASS: #{length(rows["packs"])} packs equal vanilla's")
