defmodule Valimc.Blocks.Loot do
  @moduledoc """
  Vanilla's loot tables (VMC-072a). The loot facts in `priv/loot`
  (`LootOracle`: vanilla's tables as a server loads them, and what evaluating
  them reads) parse once per VM into a native registry (`valimc_core::loot`).

  `fill/3` is `RandomizableContainer.unpackLootTable` on an empty container:
  `LootTable.fill` with the stored seed (a fresh random one when none is
  stored, where vanilla draws from the world's random sequence), from the
  centre of the container's block. `items/3` is a brushable block's
  `getRandomItems`. The world's answers come with the call: the biome at the
  loot origin, the structures exploration maps find and the next free map id.
  A table that needs one it was not told answers `{:locate, tag, radius,
  skip_known}` and is drawn again with it (VMC-051d4); without a map id, a
  map's says its scale (`Valimc.World.Maps.Explorer.chart/2`). `entity_drops/5` is a
  mob's death loot (VMC-037n), `barter/2` a piglin's barter (VMC-043d),
  `block_drops/5` a broken block's (VMC-029e);
  `furnace_smelt` finds furnace results in the cooking recipes.
  """
  alias Valimc.Blocks.CookingRecipes
  alias Valimc.Menus.Recipes
  alias Valimc.Native
  alias Valimc.Data.{TagFacts, Tags}
  alias Valimc.Protocol.{ItemData, ItemStack, ItemTypes, Registries}

  @doc "The native loot registry, parsed from the facts on first use."
  def registry do
    case :persistent_term.get({__MODULE__, :registry}, nil) do
      nil ->
        read = &Valimc.Data.Facts.read!("loot/#{&1}.json")

        tables = read.("tables")
        {:ok, registry} = Native.loot_registry(tables, registries())
        put(registry, tables)

      registry ->
        registry
    end
  end

  defp put(registry, tables) do
    :persistent_term.put({__MODULE__, :tables}, MapSet.new(Map.keys(tables)))

    :persistent_term.put(
      {__MODULE__, :copies},
      for(
        {name, table} <- tables,
        (names = copied(table)) != [],
        into: %{},
        do: {name, names}
      )
    )

    :persistent_term.put({__MODULE__, :registry}, registry)
    registry
  end

  @doc """
  Reads the tables of the world's data packs, `%{id => JSON}`, beside vanilla's or
  instead of them (VMC-053r3), under `tags` and the furnace results `smelting`.
  Gives `{commit, refused}`: `commit.()` puts them in use, and what the evaluator
  cannot run is left out and given back as `[{id, reason}]`; one of vanilla's stays
  as it was then. Where nothing changes nothing is read.

  `elsewhere`, `{given, tables, run}`, is an evaluator for what this one does not know
  (`Valimc.Commands.LootData`): `tables.(refused)` names those of the tables it runs
  instead, `run.(table, call)` draws one, and `given` is what they depend on.
  """
  def prepare(
        files,
        elsewhere \\ {nil, fn _refused -> [] end, nil},
        tags \\ Tags.current(),
        smelting \\ CookingRecipes.smelting()
      ) do
    {depends, tables_elsewhere, run} = elsewhere
    # What a furnace makes and what is in a tag is a pack's to change too.
    plain = {%{}, CookingRecipes.smelting(Recipes.vanilla()), Tags.vanilla(), nil}
    given = {files, smelting, tags, depends}

    if given == :persistent_term.get({__MODULE__, :given}, plain) do
      {fn -> :ok end, []}
    else
      registries = registries(tags, smelting)
      vanilla = Valimc.Data.Facts.read!("loot/tables.json")

      {tables, refused} =
        Enum.reduce(files, {%{}, []}, fn {id, bytes}, {tables, refused} ->
          with {:ok, %{} = table} <- JSON.decode(bytes),
               table = qualified(table),
               nil <- unknown_item(table) do
            {Map.put(tables, id, table), refused}
          else
            "" <> name -> {tables, [{id, "there is no item #{name}"} | refused]}
            _ -> {tables, [{id, "it is not a JSON object"} | refused]}
          end
        end)

      read = tables
      {tables, refused} = runnable(tables, vanilla, registries, %{}, refused)
      tables = Map.merge(vanilla, tables)
      {:ok, registry} = Native.loot_registry(tables, registries)

      others = MapSet.new(tables_elsewhere.(refused))
      known = Map.merge(tables, Map.take(read, MapSet.to_list(others)))
      sequences = sequences(files)
      elsewhere = if MapSet.size(others) > 0, do: {others, run}

      commit = fn ->
        put(registry, known)
        replace(:sequences, sequences, %{})
        replace(:elsewhere, elsewhere, nil)
        :persistent_term.put({__MODULE__, :given}, given)
        :ok
      end

      {commit, refused |> Enum.reject(fn {id, _} -> id in others end) |> Enum.sort()}
    end
  end

  # Every process is looked through when a term changes, so only then.
  defp replace(key, value, default) do
    if value != :persistent_term.get({__MODULE__, key}, default),
      do: :persistent_term.put({__MODULE__, key}, value)
  end

  @doc "`prepare/4`, put in use at once: what is refused."
  def publish(files, elsewhere \\ {nil, fn _refused -> [] end, nil}) do
    {commit, refused} = prepare(files, elsewhere)
    :ok = commit.()
    refused
  end

  @doc "Whether `table` is drawn by the other evaluator (`prepare/4`)."
  def elsewhere?(table), do: elsewhere(table) != nil

  # The one lookup that a world without such tables pays.
  defp elsewhere(table) do
    with {tables, run} <- :persistent_term.get({__MODULE__, :elsewhere}, nil),
         true <- table in tables,
         do: run,
         else: (_ -> nil)
  end

  defp sequences(files) do
    for {id, bytes} <- files, {:ok, %{} = table} <- [JSON.decode(bytes)], into: %{} do
      {id, named(table["random_sequence"])}
    end
  end

  @doc """
  The random sequence of the world that `table` draws from: vanilla's have their own
  name, a pack's says which, or nil for the level's random.
  """
  def sequence(table),
    do: Map.get(:persistent_term.get({__MODULE__, :sequences}, %{}), table, table)

  # Those the evaluator takes. It names one it does not at a time; `named` are
  # vanilla's that they refer to, empty.
  defp runnable(tables, _vanilla, _registries, _named, refused) when tables == %{},
    do: {tables, refused}

  defp runnable(tables, vanilla, registries, named, refused) do
    case reason(Map.merge(named, tables), registries) do
      nil ->
        {tables, refused}

      message ->
        without = fn id, reason ->
          tables
          |> Map.delete(id)
          |> runnable(vanilla, registries, named, [{id, reason} | refused])
        end

        case Regex.run(~r/^loot table (\S+?)(?:: (.*)| names unknown table (.*))$/s, message) do
          [_, id, "", other] when is_map_key(vanilla, other) and is_map_key(tables, id) ->
            runnable(tables, vanilla, registries, Map.put(named, other, %{}), refused)

          [_, id, "", other] when is_map_key(tables, id) ->
            without.(id, "there is no table #{other}")

          [_, id, reason] when is_map_key(tables, id) ->
            without.(id, reason)

          _ ->
            {%{}, for({id, _} <- tables, do: {id, message}) ++ refused}
        end
    end
  end

  defp reason(tables, registries) do
    {:ok, _registry} = Native.loot_registry(tables, registries)
    nil
  rescue
    error in ErlangError -> to_string(error.original)
  end

  # A file may leave the namespace of its types and names out; the facts never do.
  defp qualified(%{} = json) do
    json = Map.new(json, fn {key, value} -> {key, qualified(value)} end)
    json = if is_map_key(json, "type"), do: Map.update!(json, "type", &named/1), else: json

    case json do
      %{"type" => "minecraft:item", "name" => name} -> %{json | "name" => named(name)}
      %{"type" => "minecraft:loot_table", "value" => id} -> %{json | "value" => named(id)}
      _ -> json
    end
  end

  defp qualified(list) when is_list(list), do: Enum.map(list, &qualified/1)
  defp qualified(value), do: value

  defp unknown_item(%{"type" => "minecraft:item", "name" => name}),
    do: if(not ItemTypes.known?(name), do: name)

  defp unknown_item(%{} = json), do: json |> Map.values() |> unknown_item()
  defp unknown_item(list) when is_list(list), do: Enum.find_value(list, &unknown_item/1)
  defp unknown_item(_value), do: nil

  defp named("#" <> name), do: "#" <> named(name)
  defp named(names) when is_list(names), do: Enum.map(names, &named/1)

  defp named(name) when is_binary(name),
    do: if(String.contains?(name, ":"), do: name, else: "minecraft:" <> name)

  defp named(other), do: other

  @doc """
  The structures of a structure tag (`minecraft:eye_of_ender_located`); a list of names
  stands for itself.
  """
  def structure_tag(names) when is_list(names), do: names
  def structure_tag(tag), do: Registries.members("minecraft:worldgen/structure", tag)

  # The tags evaluation reads.
  @tagged ~w(minecraft:enchantment minecraft:instrument minecraft:worldgen/biome
             minecraft:worldgen/structure minecraft:item minecraft:entity_type)

  @doc """
  What evaluation reads: the loot registries with the tags of `tags`, the
  furnace results `smelting` and the trades.
  """
  def registries(tags \\ Tags.current(), smelting \\ CookingRecipes.smelting()) do
    tags = Tags.complete(tags)

    "loot/registries.json"
    |> TagFacts.read!(tags)
    |> Map.put("tags", Map.new(@tagged, &{&1, Registries.named(&1, tags[&1])}))
    |> Map.put("smelting", smelting)
    |> Map.put("trades", TagFacts.read!("loot/trades.json", tags))
  end

  @doc """
  The components `table` copies from its block entity onto what it drops
  (`copy_components`): a container's name, a banner's patterns (VMC-005d).
  """
  def copies(table) do
    registry()
    Map.get(:persistent_term.get({__MODULE__, :copies}), table, [])
  end

  defp copied(%{
         "type" => "minecraft:copy_components",
         "source" => "block_entity",
         "include" => include
       }),
       do: include

  defp copied(%{} = json), do: Enum.flat_map(Map.values(json), &copied/1)
  defp copied(list) when is_list(list), do: Enum.flat_map(list, &copied/1)
  defp copied(_), do: []

  @doc "Whether the facts hold `table` (vanilla fills nothing from an unknown one)."
  def known?(table) do
    registry()
    MapSet.member?(:persistent_term.get({__MODULE__, :tables}), table)
  end

  @doc "The names of all tables the facts hold."
  def names do
    registry()
    MapSet.to_list(:persistent_term.get({__MODULE__, :tables}))
  end

  @doc """
  The container a table fills: `{:ok, slots, next_map}` with `slots` a tuple
  of `size` stacks or nil. Options: `:size` (27), `:luck` (0.0), `:biome`
  (the loot origin's biome identifier), `:structures` (`[{tag, {x, y, z} |
  nil}]` exploration maps find, `"*"` for any: nothing by default),
  `:next_map` (nil), `:registry` (another native registry, for checks).
  """
  def fill(table, seed, position, opts \\ []) when is_binary(table) and is_integer(seed) do
    case elsewhere(table) do
      nil -> native_fill(table, seed, position, opts)
      run -> run.(table, {:fill, seed, position, opts})
    end
  end

  defp native_fill(table, seed, {x, y, z}, opts) do
    size = Keyword.get(opts, :size, 27)

    with {:ok, {tags, next_map}} when is_list(tags) <-
           call(fn ->
             Native.loot_fill(
               Keyword.get_lazy(opts, :registry, &registry/0),
               table,
               seed(seed),
               Keyword.get(opts, :luck, 0.0) * 1.0,
               {x + 0.5, y + 0.5, z + 0.5},
               size,
               Keyword.get(opts, :biome),
               Keyword.get(opts, :structures, [{"*", nil}]),
               Keyword.get(opts, :next_map)
             )
           end),
         {:ok, stacks} <- stacks(tags) do
      {:ok, List.to_tuple(stacks), next_map}
    else
      {:ok, {:locate, _, _, _} = locate} -> locate
      error -> error
    end
  end

  @doc """
  A brushable block's items: `{:ok, stacks, next_map}` (options as `fill/4`).
  From a world's random sequence at `{lo, hi}` instead of a seed, as `/loot` draws
  (each table's sequence has its name), `{:ok, stacks, {lo, hi}}` with its state after the draws;
  `entity_drops/5` and `block_drops/5` take one too. From a level's random (`JavaRandom`)
  as `{:legacy, state}`, `{:ok, stacks, state}`.
  """
  def items(table, seed, position, opts \\ []) when is_binary(table) do
    case elsewhere(table) do
      nil -> native_items(table, seed, position, opts)
      run -> run.(table, {:items, seed, position, opts})
    end
  end

  defp native_items(table, seed, {x, y, z}, opts) do
    with {:ok, {tags, next_map, state}} when is_list(tags) <-
           call(fn ->
             Native.loot_items(
               Keyword.get_lazy(opts, :registry, &registry/0),
               table,
               seed(seed),
               Keyword.get(opts, :luck, 0.0) * 1.0,
               {x + 0.5, y + 0.5, z + 0.5},
               Keyword.get(opts, :biome),
               Keyword.get(opts, :structures, [{"*", nil}]),
               Keyword.get(opts, :next_map)
             )
           end),
         {:ok, stacks} <- stacks(tags) do
      {:ok, stacks, state || next_map}
    else
      {:ok, {:locate, _, _, _} = locate} -> locate
      error -> error
    end
  end

  # What `entity_drops/5` and `block_drops/5` give: with the state of the
  # sequence drawn from, if any.
  defp drawn({:ok, {tags, state}}) do
    with {:ok, stacks} <- stacks(tags),
         do: if(state, do: {:ok, stacks, state}, else: {:ok, stacks})
  end

  defp drawn(error), do: error

  @doc """
  What a piglin gives for a gold ingot (`PiglinAi.getBarterResponseItems`,
  VMC-043d): the bartering table from `seed`, as `{:ok, stacks}`. Vanilla
  draws from the world's random sequence for the table; a caller passes a
  seed from its own random.
  """
  def barter(seed, opts \\ []) when is_integer(seed),
    do: entity_drops("minecraft:gameplay/piglin_bartering", seed, {0.0, 0.0, 0.0}, %{}, opts)

  @doc """
  An entity's death drops (`LivingEntity.dropFromLootTable`): `{:ok, stacks}`.
  `death` holds `:type` (the dead one's own, nil when not known), `:on_fire`, `:baby`, `:vehicle` (the type name of what the
  victim rides, or nil), `:killed_by_player`, and `:attacker` and
  `:direct_attacker`, each the living attacker's main-hand stack (nil for an
  empty hand) or `:none` when there is no living one, with `:attacker_type`
  and `:direct_attacker_type` their entity types, and `:properties`, the
  entity's own as `[{name, value}]` its tables' predicates read (VMC-043c: a
  sheep's colour and shearing). Options as `fill/4` (`:luck` the killing
  player's). A gift's or shearing's table (eggs, wool) reads the same, and a
  fishing hook's (its `fishing_hook/in_open_water`).
  """
  def entity_drops(table, seed, position, death, opts \\ [])
      when is_binary(table) and is_map(death) do
    case elsewhere(table) do
      nil -> native_entity(table, seed, position, death, opts)
      run -> run.(table, {:entity, seed, position, death, opts})
    end
  end

  defp native_entity(table, seed, {x, y, z}, death, opts) do
    death =
      {Map.get(death, :on_fire, false), Map.get(death, :baby, false), Map.get(death, :vehicle),
       Map.get(death, :killed_by_player, false),
       attacker(Map.get(death, :attacker, :none), Map.get(death, :attacker_type)),
       attacker(Map.get(death, :direct_attacker, :none), Map.get(death, :direct_attacker_type)),
       {Map.get(death, :type), Map.get(death, :properties, []), source(Map.get(death, :source))}}

    call(fn ->
      Native.loot_entity(
        Keyword.get_lazy(opts, :registry, &registry/0),
        table,
        seed,
        Keyword.get(opts, :luck, 0.0) * 1.0,
        {x * 1.0, y * 1.0, z * 1.0},
        death,
        Keyword.get(opts, :biome)
      )
    end)
    |> drawn()
  end

  # The killing damage (VMC-043d): its type's tags, its entities' types.
  defp source(nil), do: nil

  defp source(%{tags: tags, direct: direct, source: source, is_direct: is_direct} = damage),
    do: {tags, direct, source, is_direct, Map.get(damage, :properties, [])}

  @doc """
  A broken block's drops (`BlockBehaviour.getDrops`, VMC-029e): `{:ok,
  stacks}`. `break` holds `:state` (the block state broken), `:tool` (the
  stack it was broken with, nil for an empty hand), `:entity` (whether an
  entity broke it), `:radius` (an explosion's, or nil), `:above` and
  `:below` (the states there, which location checks read) and `:dynamic`
  (the dynamic drops by name, `[{name, [item]}]`). Options as `fill/4`.
  """
  def block_drops(table, seed, position, break, opts \\ [])
      when is_binary(table) and is_map(break) do
    case elsewhere(table) do
      nil -> native_block(table, seed, position, break, opts)
      run -> run.(table, {:block, seed, position, break, opts})
    end
  end

  defp native_block(table, seed, {x, y, z}, break, opts) do
    neighbours =
      for {offset, key} <- [{{0, 1, 0}, :above}, {{0, -1, 0}, :below}],
          state = Map.get(break, key),
          state != nil,
          do: Tuple.insert_at(block_name(state), 0, offset)

    {name, properties} = block_name(break.state)
    tool = tool(Map.get(break, :tool))
    radius = Map.get(break, :radius)

    call(fn ->
      Native.loot_block(
        Keyword.get_lazy(opts, :registry, &registry/0),
        table,
        seed,
        {x + 0.5, y + 0.5, z + 0.5},
        {name, properties, tool, Map.get(break, :entity, false), radius && radius * 1.0,
         neighbours, Map.get(break, :dynamic, [])}
      )
    end)
    |> drawn()
  end

  defp block_name(state) do
    name = "minecraft:" <> Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(state))
    {name, Valimc.Data.Blocks.properties(state)}
  end

  defp tool(nil), do: {"minecraft:air", []}

  defp tool(%ItemStack{item_id: id, components: components}),
    do:
      {Valimc.Protocol.ItemTypes.item(id)["name"],
       components |> Map.get("minecraft:enchantments", %{}) |> Map.to_list()}

  defp attacker(:none, _type), do: nil
  defp attacker(stack, type), do: {type, mainhand(stack)}

  defp mainhand(nil), do: []

  defp mainhand(%ItemStack{components: components}),
    do: components |> Map.get("minecraft:enchantments", %{}) |> Map.to_list()

  @doc """
  The seed that a `stored` one stands for. 0 means none: vanilla then draws
  from the world's random sequence for the table; a fresh seed gives the same
  distribution.
  """
  def seed(stored)

  def seed(0) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    if seed == 0, do: 1, else: seed
  end

  def seed(seed), do: seed

  defp call(fun) do
    case fun.() do
      {:ok, _} = ok -> ok
      {:error, _} = error -> error
      other -> {:ok, other}
    end
  rescue
    e in ErlangError -> {:error, e.original}
  end

  defp stacks(tags) do
    Enum.reduce_while(tags, {:ok, []}, fn
      nil, {:ok, acc} ->
        {:cont, {:ok, [nil | acc]}}

      # A count of nothing leaves an empty stack in its place.
      {:compound, %{"count" => {:int, count}}}, {:ok, acc} when count < 1 ->
        {:cont, {:ok, [nil | acc]}}

      {:compound, fields}, {:ok, acc} ->
        {smelted, fields} = Map.pop(fields, "smelted")

        case ItemData.stack({:compound, fields}) do
          {:ok, stack} ->
            stack = if smelted, do: CookingRecipes.smelted(stack, elem(smelted, 1)), else: stack
            {:cont, {:ok, [stack && ItemStack.normalize(stack) | acc]}}

          {:unsupported, names} ->
            {:halt, {:error, {:unsupported_components, names}}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end
end
