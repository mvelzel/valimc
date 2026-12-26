# Registries out of data packs (VMC-008c1) against `RegistryPack`: which elements load
# and what clients are sent of them, then a whole pack's registries, tags and facts.
#
#   mix run --no-start scripts/check_registry_pack.exs CASES WORLD LOADED ENCHANTMENTS
#
# What an enchantment asks for is sent as its file has it, so `RegistryPack verify` tells
# whether a client reads of ENCHANTMENTS what it reads of vanilla's.
alias Valimc.Commands.Datapacks
alias Valimc.Commands.LootData.Requirements
alias Valimc.Data.{NBT, Registries, TagFacts, Tags}
alias Valimc.Protocol.{Data, Packets, RegistryFormats}

[cases, world, loaded, enchantments] = System.argv()
:ok = Application.ensure_loaded(:valimc)
json = &(&1 |> File.read!() |> JSON.decode!())

decoded = fn hex ->
  {:ok, tag} = hex |> Base.decode16!(case: :lower) |> NBT.decode(NBT.disk_limits())
  tag
end

wrong =
  for {registry, rows} <- json.(cases), [element, sent] <- rows, reduce: [] do
    wrong ->
      ours = RegistryFormats.read(registry, element, &Requirements.check/2)

      case {sent, ours} do
        {nil, {:error, _}} ->
          wrong

        {hex, {:ok, _}} when hex != nil and registry == "minecraft:enchantment" ->
          wrong

        {hex, {:ok, tag}} when hex != nil ->
          vanilla = decoded.(hex)
          ours = RegistryFormats.network(registry, tag)
          if vanilla == ours, do: wrong, else: [{registry, element, vanilla, ours} | wrong]

        _ ->
          [{registry, element, sent && decoded.(sent), ours} | wrong]
      end
  end

for {registry, element, vanilla, ours} <- Enum.take(wrong, 9) do
  IO.puts("#{registry} #{JSON.encode!(element)}")

  IO.puts(
    "  vanilla #{inspect(vanilla, limit: :infinity)}\n  ours    #{inspect(ours, limit: :infinity)}"
  )
end

if wrong != [], do: raise("#{length(wrong)} elements differ from vanilla's")

sent =
  for [element, _] <- json.(cases)["minecraft:enchantment"] do
    case RegistryFormats.read("minecraft:enchantment", element, &Requirements.check/2) do
      {:ok, tag} ->
        tag
        |> NBT.encode(NBT.disk_limits())
        |> IO.iodata_to_binary()
        |> Base.encode16(case: :lower)

      _ ->
        nil
    end
  end

File.write!(enchantments, JSON.encode!(sent))

tags = Datapacks.tags_at_start!(world)
Tags.publish(Tags.prepare(tags))
Data.publish_tags(Data.update_tags(tags))
vanilla = json.(loaded)

for {registry, rows} <- vanilla["sent"] do
  names = Enum.map(rows, &hd/1)

  if Registries.names(tags, registry) != names,
    do:
      raise(
        "#{registry}: #{inspect(Registries.names(tags, registry))}, vanilla #{inspect(names)}"
      )

  elements = Registries.elements(tags, registry)

  for [name, hex] <- rows do
    ours = elements[name] && RegistryFormats.network(registry, elements[name].tag)
    vanilla = hex && decoded.(hex)

    same =
      if registry == "minecraft:enchantment",
        do: ours == nil == (hex == nil),
        else: ours == vanilla

    if not same, do: raise("#{registry} #{name}: #{inspect(ours)}")
  end

  # A tag that holds nothing says as little as none.
  filled = fn tags -> for {name, [_ | _] = ids} <- tags, into: %{}, do: {name, Enum.sort(ids)} end
  [own, theirs] = Enum.map([tags[registry] || %{}, vanilla["tags"][registry]], filled)
  if own != theirs, do: raise("tags of #{registry}: #{inspect(own)}, vanilla #{inspect(theirs)}")
end

facts = %{
  "paintings" => ["registry/hanging_facts.json", "paintings"],
  "songs" => ["physics/jukebox_songs.json", "songs"],
  "instruments" => ["protocol/instruments.json", "instruments"],
  "damage_types" => ["registry/combat_facts.json", "damage_types"],
  "variants" => ["registry/animal_facts.json", "variants"],
  "sound_variants" => ["registry/animal_facts.json", "sound_variants"],
  "enchantments" => ["loot/registries.json", "enchantments"],
  "biomes" => ["worldgen/biomes.json"],
  "timelines" => ["registry/environment.json", "timelines"],
  "dimension_types" => ["registry/environment.json", "dimension_types"],
  "archetypes" => ["registry/ai_facts.json", "sulfur_cube_archetypes", "archetypes"]
}

# Floats of vanilla's are written as their shortest text there and as doubles here.
even = fn even, term ->
  case term do
    %{} -> Map.new(term, fn {key, value} -> {key, even.(even, value)} end)
    [_ | _] -> Enum.map(term, &even.(even, &1))
    number when is_float(number) -> Valimc.Data.Float32.round(number)
    other -> other
  end
end

# A colour in parts, as vanilla writes it: in whole 255ths, how solid first.
hex = fn parts ->
  {rgb, solid} = Enum.split(parts, 3)
  "#" <> Base.encode16(for(p <- solid ++ rgb, into: <<>>, do: <<floor(p * 255)>>), case: :lower)
end

# Where two terms differ, as `{path, vanilla, ours}`.
differ = fn
  _differ, same, same, _path ->
    []

  differ, %{} = theirs, %{} = ours, path ->
    (Map.keys(theirs) ++ Map.keys(ours))
    |> Enum.uniq()
    |> Enum.flat_map(&differ.(differ, theirs[&1], ours[&1], [&1 | path]))

  differ, [_ | _] = theirs, [_ | _] = ours, path when length(theirs) == length(ours) ->
    [theirs, ours, 0..(length(ours) - 1)]
    |> Enum.zip()
    |> Enum.flat_map(fn {a, b, i} -> differ.(differ, a, b, [i | path]) end)

  _differ, "#" <> _ = theirs, [_, _, _ | _] = ours, path ->
    if theirs == hex.(ours), do: [], else: [{Enum.reverse(path), theirs, ours}]

  _differ, theirs, ours, path ->
    [{Enum.reverse(path), theirs, ours}]
end

for {key, [file | path]} <- facts do
  [ours, theirs] =
    Enum.map(
      [Enum.reduce(path, TagFacts.read!(file, tags), &Map.fetch!(&2, &1)), vanilla["facts"][key]],
      &even.(even, &1)
    )

  # Of a biome the generator's part; what is written in place it reads from vanilla's extraction.
  named = fn biome ->
    biome
    |> Map.update!("carvers", &List.wrap/1)
    |> Map.update!("features", fn steps ->
      for step <- steps,
          do: step -- Enum.filter(step, &(&1 in ["written in place", "[unregistered]"]))
    end)
  end

  [ours, theirs] =
    if key == "biomes",
      do: [
        Map.new(ours, fn {name, b} ->
          {name, named.(Map.drop(b, ~w(attributes effects)))}
        end),
        Map.new(theirs, fn {name, b} -> {name, named.(b)} end)
      ],
      else: [ours, theirs]

  found = differ.(differ, theirs, ours, [])
  if found != [], do: raise("facts of #{key}: #{inspect(Enum.take(found, 5))}")
end

# The packets of the configuration take what is in force.
true = Enum.all?(Packets.configuration(), fn {_, body} -> IO.iodata_length(body) > 0 end)
# Other checks may follow in this VM.
Tags.publish(Tags.prepare(Tags.vanilla()))
Data.publish_tags(Data.update_tags(Tags.vanilla()))
count = cases |> json.() |> Enum.map(fn {_, rows} -> length(rows) end) |> Enum.sum()

IO.puts(
  "PASS: #{count} elements as vanilla reads them, #{map_size(vanilla["sent"])} registries of a pack"
)
