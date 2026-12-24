# What vanilla's spawn eggs make (SpawnEggOracle, VMC-043f) against
# `Entity.Creation` and `Entity.EntityTag`: every egg's type; a mob's save
# after entity data and after an egg's components, compared through the
# tags `EntityTag.write/1` gives; where a body stands; and which mobs have a
# baby from their egg, with what it saves.
alias Valimc.Data.NBT
alias Valimc.Entity.{Body, Creation, EntityTag}
alias Valimc.Protocol.ItemStack

[path] = System.argv()
Valimc.Entity.MobFacts.install!()
Valimc.Data.BlockFacts.install!()
{fixtures, :ok, ""} = :json.decode(File.read!(path), :ok, %{null: nil})

nbt = fn hex ->
  {:ok, {:compound, tags}} = hex |> Base.decode16!(case: :lower) |> NBT.decode()
  tags
end

stack = fn hex ->
  {:ok, stack} = hex |> Base.decode16!(case: :lower) |> ItemStack.decode()
  stack
end

family? = fn type -> match?({:ok, _}, Body.new(type)) end

# Values as they compare: numbers with their tag types, lists in order, and
# only the attributes the body holds (vanilla saves each it ever read).
by_id = fn list ->
  Map.new(NBT.items(list), fn {:compound, fields} -> {fields["id"], fields} end)
end

same = fn
  "attributes", ours, theirs ->
    theirs = by_id.(theirs)
    Enum.all?(by_id.(ours), fn {id, fields} -> theirs[id] == fields end)

  "active_effects", ours, theirs ->
    by_id.(ours) == by_id.(theirs)

  _key, ours, theirs ->
    NBT.identity_key(ours) == NBT.identity_key(theirs)
end

compare = fn label, body, save, skip ->
  ours = EntityTag.write(body)

  for key <- Enum.uniq(Map.keys(ours) ++ EntityTag.keys(body.type)),
      key not in skip,
      ours[key] != nil or save[key] != nil,
      ours[key] == nil or save[key] == nil or not same.(key, ours[key], save[key]) do
    {label, key, ours[key], save[key]}
  end
end

report = fn differences ->
  if differences != [] do
    # One of each kind: what a fix is about shows once.
    for {_, [d | _] = all} <- Enum.group_by(differences, &{elem(&1, 0), elem(&1, 1)}),
        do: IO.puts("#{length(all)}x " <> inspect(d, limit: 40, printable_limit: 200))

    raise("#{length(differences)} spawn egg differences")
  end
end

for {egg, type} <- fixtures["eggs"] do
  ^type = Creation.type(ItemStack.new(egg))
  %{item_id: id} = Creation.egg(type)
  ^id = Valimc.Protocol.ItemTypes.id(egg)
  true = Valimc.Blocks.Dispensing.spawn_egg?(ItemStack.new(egg))
end

tagged =
  for r <- fixtures["tags"], family?.(r["type"]), do: r

tagged
|> Enum.flat_map(fn r ->
  data = nbt.(r["data"])
  {patch, _left} = EntityTag.read(r["type"], data)
  {:ok, body} = Body.new(r["type"])
  body = EntityTag.apply(body, patch)

  # A mob faces at random, and a zombie villager has a random profession,
  # until its data says; a shulker takes no motion (`setDeltaMovement`),
  # which its tick never reads; an allay and a sulfur cube decide themselves what
  # they pick up, and a villager and its like always do in ValiMC.
  skip = for key <- ["Rotation", "VillagerData"], not Map.has_key?(data, key), do: key
  skip = if r["type"] == "minecraft:shulker", do: ["Motion" | skip], else: skip

  skip =
    if r["type"] in ~w(minecraft:allay minecraft:sulfur_cube minecraft:villager
                       minecraft:dolphin minecraft:piglin minecraft:pillager
                       minecraft:fox minecraft:panda),
      do: ["CanPickUpLoot" | skip],
      else: skip

  # A skeleton that is not in snow saves -1; ValiMC's counts from its first tick on.
  skip = if r["type"] == "minecraft:skeleton", do: ["FreezingTime" | skip], else: skip

  # A wild wolf's most health is always 8: vanilla lowers a higher health to
  # it on the next tick, ValiMC at once.
  skip =
    if r["type"] == "minecraft:wolf" and data["Owner"] == nil, do: ["Health" | skip], else: skip

  compare.({:tags, r["type"]}, body, nbt.(r["save"]), skip)
end)
|> report.()

# The keys components set; the rest is a fresh mob's.
given =
  ~w(CustomName Color CollarColor variant sound_variant Variant RabbitType Type type) ++
    ~w(VillagerData VillagerDataFinalized)

fixtures["components"]
|> Enum.flat_map(fn r ->
  egg = stack.(r["egg"])
  {:ok, body} = Creation.from_item(egg, r["type"], :spawn_item_use, 0.0, false)
  body = EntityTag.apply(%{body | mob: %{body.mob | patch: nil}}, body.mob.patch)
  save = nbt.(r["save"])
  "{data:" <> _ = body.preserved

  for d <- compare.({:components, r["type"]}, body, save, []), elem(d, 1) in given, do: d
end)
|> report.()

for [type, inside, below, above, offset] <- fixtures["positions"] do
  read = fn
    {0, 64, 0} -> inside
    {0, 63, 0} -> below
    _ -> 0
  end

  {:ok, {0.5, y, 0.5}} = Creation.point(type, {0, 64, 0}, read, above)

  if y != 64 + offset,
    do: raise("position #{inspect({type, inside, below, above, offset})}: #{y}")
end

# Which mobs have a baby from their egg, and what it saves; its own draws
# (sound variants, a chick's egg time, an armadillo's scute time) are its
# family's stage's.
# A type without a family in ValiMC is a plain mob and has no baby yet: its
# family takes it off this list.
bare =
  Enum.map(
    ~w(zoglin),
    &("minecraft:" <> &1)
  )

babies = for r <- fixtures["babies"], family?.(r["type"]), r["type"] not in bare, do: r

babies
|> Enum.flat_map(fn r ->
  {:ok, body} = Body.new(r["type"])
  body = %{body | mob: %{body.mob | ai: %{random: Valimc.Data.JavaRandom.new(5)}}}
  parent = Valimc.Entity.Store.body_record(body, <<1::128>>, {4.25, 64.0, 2.75})
  record = Valimc.Native.mob_oracle_ai_egg(parent, Valimc.Data.JavaRandom.new(99))

  cond do
    record == nil and r["save"] == nil ->
      []

    record == nil or r["save"] == nil ->
      [{:baby, r["type"], record != nil, r["save"] != nil}]

    true ->
      {:ok, baby} = Body.restore(record)
      # A fresh polar bear's anger ended at 0, as good as the -1 of none.
      skip = ~w(CustomName EggLayTime scute_time sound_variant VillagerData anger_end_time)
      # A young panda's genes change now and then by its own random, which
      # nothing seeds (`animals` compares them).
      skip = if r["type"] == "minecraft:panda", do: ~w(MainGene HiddenGene) ++ skip, else: skip

      # Vanilla saves a foal with its type's health, above its own most, until
      # its first tick; ours starts with its own.
      skip =
        if r["type"] in ~w(minecraft:horse minecraft:donkey), do: ["Health" | skip], else: skip

      # One of a baby panda's genes is any, drawn from its own unseeded random.
      skip =
        if r["type"] == "minecraft:panda", do: ["MainGene", "HiddenGene" | skip], else: skip

      # A sulfur cube decides itself what it picks up.
      skip = if r["type"] == "minecraft:sulfur_cube", do: ["CanPickUpLoot" | skip], else: skip
      compare.({:baby, r["type"], r["parent_baby"]}, baby, nbt.(r["save"]), skip)
  end
end)
|> report.()

IO.puts(
  "PASS: #{length(tagged)} entity data loads, #{length(fixtures["components"])} component eggs and #{length(fixtures["positions"])} positions equal vanilla's"
)
