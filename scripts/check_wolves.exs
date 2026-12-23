# One vanilla wolf at a time (WolfOracle, VMC-043g) against ours: what a
# player's hand does to it (`mob_section_interact`), what a hit does
# (`mob_section_hurt`), and packs finishing their spawn as one group
# (`mob_oracle_ai_finalize`). Its data, health, armour, sounds, events and
# randoms must equal vanilla's.
alias Valimc.Entity.{Body, Store}
alias Valimc.Living.DamageSource
alias Valimc.Native

Code.require_file("wolf_records.exs", __DIR__)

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

# A wolf of a row in a section of its own.
wolf = fn before ->
  {:ok, body} = Body.new("minecraft:wolf")
  body = WolfRecords.put(body, before["data"], before["health"] * 1.0)
  body = %{body | mob: %{body.mob | ai: %{random: before["seed"]}}}
  section = Native.mob_section_oracle_new()
  record = Store.body_record(body, <<1::64, 100::64>>, at)
  {:ok, _} = Native.mob_section_insert(section, [{1, record}], false)
  section
end

left = fn section ->
  [record] = Native.mob_section_records(section, [1])
  living = record.mob.living

  %{
    data: WolfRecords.data(record),
    health: bits.(living.health.value),
    maximum: get_in(record.mob.attributes, ["minecraft:max_health", :base]) || 8.0,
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

for {row, n} <- Enum.with_index(rows["hands"]) do
  section = wolf.(row["before"])
  stack = WolfRecords.item(row["item"], row["count"], row["damage"])
  infinite = row["mode"] == "creative"

  {taken, hand, swing, events, drops} =
    case Native.mob_section_interact(section, 1, stack, who, {infinite, row["sneaking"], 0.0}, []) do
      {:ok, {{:done, hand, swing, events, nil, drops, nil, _, false}, _, _}} ->
        {true, hand, swing, events, drops}

      {:ok, {:pass, _, _}} ->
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

      {Valimc.Protocol.ItemTypes.item(stack.item_id)["name"], WolfRecords.worn(stack),
       [ax + x, ay + y, az + z]}
    end

  got =
    Map.merge(left.(section), %{
      taken: taken,
      held: held,
      swing: swing,
      sounds: heard.(events),
      drops: dropped
    })

  want =
    Map.merge(state.(row["after"]), %{
      taken: row["taken"],
      held: {row["left"], row["left_count"], row["left_damage"]},
      swing: row["swing"],
      sounds: wanted.(row["sounds"]),
      drops: for(d <- row["drops"], do: {d["item"], d["damage"], Enum.map(d["position"], double)})
    })

  compare.("hand #{n} (#{inspect(Map.drop(row, ["after", "sounds"]))})", want, got)
end

IO.puts("PASS: #{length(rows["hands"])} hands on wolves equal vanilla's")

# ## Hits

by = %{
  uuid: <<1::64, 1::64>>,
  entity_id: 2,
  player: true,
  type: "minecraft:player",
  mainhand: nil
}

for {row, n} <- Enum.with_index(rows["hits"]) do
  section = wolf.(row["before"])
  by = if row["kind"] == "player_attack", do: by

  hit = %{
    source: DamageSource.new(String.to_atom(row["kind"])),
    amount: float.(row["amount"]),
    attacker: by,
    direct: by,
    position: by && {3.5, 64.0, 2.5}
  }

  {:ok, {outcome, events, _}} = Native.mob_section_hurt(section, 1, hit)

  got = Map.merge(left.(section), %{hurt: elem(outcome, 0), sounds: heard.(events)})

  want =
    Map.merge(state.(row["after"]), %{hurt: row["hurt"], sounds: wanted.(row["sounds"])})

  compare.("hit #{n} (#{inspect(Map.drop(row, ["after", "sounds"]))})", want, got)
end

IO.puts("PASS: #{length(rows["hits"])} hits on wolves equal vanilla's")

# ## Packs

for {pack, n} <- Enum.with_index(rows["packs"]) do
  biome = Valimc.Protocol.Data.registry_id("minecraft:worldgen/biome", pack["biome"])

  entries =
    for {member, i} <- Enum.with_index(pack["members"]) do
      {:ok, body} = Body.spawned("minecraft:wolf", :natural)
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
      "pack #{n} in #{pack["biome"]}",
      %{data: member["data"], sounds: member["sound_variant"], seed: member["seed_after"]},
      %{
        data: WolfRecords.data(record),
        sounds: record.data.sound_variant,
        seed: record.mob.ai.random
      }
    )
  end
end

IO.puts("PASS: #{length(rows["packs"])} wolf packs equal vanilla's")
