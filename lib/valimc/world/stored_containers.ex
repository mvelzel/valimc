defmodule Valimc.World.StoredContainers do
  @moduledoc """
  Containers kept as vanilla's compound (`Valimc.World.BlockEntities`) become
  owned ones (`Valimc.World.Containers`): what a structure template or an
  imported chunk gave a chest, pot, furnace or any other container.

  `adopt/4` takes every one ValiMC can hold as it is, as the section gets it:
  when its chunk is generated, when `/place` writes it, and when a section
  from before this loads. One with a loot table waits, as in vanilla, until
  something reads its contents: `unpack/6` is
  `RandomizableContainer.unpackLootTable`. Vanilla's fill for the stored seed
  (a fresh one when none is stored) becomes its contents, the stored `Items`
  are ignored, and a table the server does not know fills nothing. The entry
  and the compound's removal commit in one frame, so loot never rolls twice.

  A compound with anything else (a lock, items ValiMC cannot hold) stays.
  """
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.Loot
  alias Valimc.Data.NBT
  alias Valimc.Storage.Anvil.BlockEntity
  alias Valimc.World.{BlockEntities, Containers}
  alias Valimc.World.Maps.Explorer

  # `RandomizableContainer`'s implementers.
  @randomizable [
    :chest,
    :barrel,
    :shulker_box,
    :hopper,
    :dropper,
    :dispenser,
    :crafter,
    :decorated_pot
  ]
  @loot_fields ~w(LootTable LootTableSeed)

  @doc """
  `{containers, entities}` with the convertible compounds at `positions`
  owned; `block` gives the state at a position. A compound beside an entry
  is an older block's and goes.
  """
  def adopt(%Containers{} = containers, %BlockEntities{} = entities, key, positions, block) do
    Enum.reduce(Enum.sort(positions), {containers, entities}, fn position,
                                                                 {containers, entities} ->
      state = block.(position)

      with true <- Valimc.Blocks.block_entity(state) != nil,
           %{nbt: nbt} <- BlockEntities.live(entities, position, state),
           false <- Map.has_key?(containers.entries, position) and :stale,
           {:ok, tag} <- NBT.read(nbt),
           {:ok, ^position, held} <- BlockEntity.convert(tag, state),
           {:ok, containers, _} <- own(containers, key, position, held) do
        {containers, BlockEntities.drop(entities, position)}
      else
        :stale -> {containers, BlockEntities.drop(entities, position)}
        _ -> {containers, entities}
      end
    end)
  end

  @doc """
  An entry at `position` holding what `Valimc.Storage.Anvil.BlockEntity.convert/2`
  read: `{:ok, containers, entry}`, or `:error` for one ValiMC cannot hold.
  """
  def own(_containers, _key, _position, {:preserved, _}), do: :error

  def own(containers, key, position, {:named, name, held}) do
    with {:ok, containers, entry} <- own(containers, key, position, held),
         {:ok, _, _} = named <- Containers.put_name(containers, position, entry.revision, name) do
      named
    else
      _ -> :error
    end
  end

  def own(containers, key, position, held) do
    with {:ok, containers, entry} <-
           Containers.create_owned(containers, key, position, kind(held)),
         {:ok, _, _} = owned <- put(containers, position, entry.revision, held) do
      owned
    else
      _ -> :error
    end
  end

  @doc """
  The owned entry at `position` holding what its new compound `tag` says
  instead (`BlockEntity.loadWithComponents`), under its next revision:
  `{:ok, containers}`, or `:error` for one ValiMC cannot hold.
  """
  def reload(%Containers{} = containers, position, block, tag) do
    entry = Map.fetch!(containers.entries, position)

    with {:ok, ^position, held} when elem(held, 0) != :preserved <-
           BlockEntity.convert(tag, block),
         {name, held} =
           with({:named, name, held} <- held, do: {name, held}, else: (_ -> {nil, held})),
         {:ok, containers, next} <- put(containers, position, entry.revision, held),
         {:ok, containers, _} <- Containers.put_name(containers, position, next.revision, name) do
      {:ok, containers}
    else
      _ -> :error
    end
  end

  defp kind({:chest, _}), do: :chest
  defp kind({:brewing, _}), do: :brewing_stand
  defp kind({:campfire, _}), do: :campfire
  defp kind({_, %{kind: kind}}), do: kind

  defp put(containers, position, revision, held) do
    case held do
      {:chest, slots} ->
        Containers.replace(containers, position, revision, slots)

      {:storage, %{slots: slots}} ->
        Containers.replace(containers, position, revision, slots)

      {:machine, %{slots: slots, cooldown: cooldown}} ->
        with {:ok, containers, entry} <-
               Containers.replace(containers, position, revision, slots),
             {:ok, containers} <-
               Containers.put_cooldown(containers, position, entry.revision, cooldown),
             do: {:ok, containers, containers.entries[position]}

      {:cooking, %{cooking: cooking, recipes: recipes}} ->
        Containers.replace_cooking(containers, position, revision, cooking, recipes)

      {:brewing, brewing} ->
        Containers.replace_brewing(containers, position, revision, brewing)

      {:campfire, campfire} ->
        Containers.replace_campfire(containers, position, revision, campfire)

      {:crafter, crafter} ->
        Containers.replace_crafter(containers, position, revision, crafter)

      {:holder, entry} ->
        Containers.put_holder(containers, position, revision, entry)
    end
  end

  @doc "Whether the container `block` at `position` holds loot ValiMC can roll."
  def unrolled?(containers, entities, position, block),
    do: match?({:ok, _, _, _}, unrolled(containers, entities, position, block))

  @doc """
  Roll the loot of the container at `position`: `{:ok, containers, entities,
  entry}` with the filled owned entry, or `:error` when there is nothing
  ValiMC can roll or the fill does not fit. `opts`: `:luck` (0.0), `:biome`
  (a function giving the biome there), `:dimension`, `:structures` (`Loot.fill/4`;
  `{:locate, tag, radius, skip_known}` for one a table's explorer map needs and
  was not told) and `:fresh`, the seed of a container that stores none.
  """
  def unpack(%Containers{} = containers, %BlockEntities{} = entities, key, position, block, opts) do
    with {:ok, table, seed, held} <- unrolled(containers, entities, position, block),
         {:ok, held} <- fill(held, table, seed, position, opts),
         {:ok, containers, entry} <- own(containers, key, position, held) do
      {:ok, containers, BlockEntities.drop(entities, position), entry}
    else
      {:locate, _, _, _} = search -> search
      _ -> :error
    end
  end

  @doc "The compound of the owned `entry` of the container `block` at `position`."
  def tag(position, block, entry) do
    # A crafter's `triggered` is its block state's (VMC-032c6e).
    entry =
      if Valimc.Blocks.Crafter.crafter?(block),
        do: Map.put(entry, :triggered, Valimc.Blocks.Crafter.triggered?(block)),
        else: entry

    BlockEntity.container_tag(position, Types.type_name(Types.type_id(block)), entry)
  end

  @doc """
  The preserved container at `position` owned with its contents and name but
  without its lock and the components nothing reads (VMC-005d):
  `{:ok, containers, entities}`, or `:error` when there is none, it holds loot
  (`unpack/6`) or ValiMC cannot hold the rest. A shulker box's item keeps its
  lock, so its compound is not released.
  """
  def release(%Containers{} = containers, %BlockEntities{} = entities, key, position, block) do
    with true <- Valimc.Blocks.block_entity(block) not in [nil, :shulker_box],
         false <- is_map_key(containers.entries, position),
         {:compound, fields} <- BlockEntities.tag(entities, position, block),
         false <- is_map_key(fields, "LootTable"),
         bare = {:compound, Map.drop(fields, ["lock", "components"])},
         {:ok, ^position, held} <- BlockEntity.convert(bare, block),
         {:ok, containers, _} <- own(containers, key, position, held) do
      {:ok, containers, BlockEntities.drop(entities, position)}
    else
      _ -> :error
    end
  end

  @doc "The loot table an unrolled container at `position` rolls, or nil."
  def table(containers, entities, position, block) do
    case unrolled(containers, entities, position, block) do
      {:ok, table, _seed, _held} -> table
      _ -> nil
    end
  end

  # The table, its seed and the container as it is without contents.
  defp unrolled(containers, entities, position, block) do
    with true <- Valimc.Blocks.block_entity(block) in @randomizable,
         false <- Map.has_key?(containers.entries, position),
         %{nbt: nbt} <- BlockEntities.live(entities, position, block),
         {:ok, {:compound, fields}} <- NBT.read(nbt),
         {:string, table} <- fields["LootTable"],
         {:ok, seed} <- seed(fields["LootTableSeed"]),
         bare = {:compound, Map.drop(fields, ["Items", "item" | @loot_fields])},
         {:ok, ^position, held} when elem(held, 0) != :preserved <-
           BlockEntity.convert(bare, block) do
      {:ok, qualified(table), seed, held}
    else
      _ -> :error
    end
  end

  defp fill({:named, name, held}, table, seed, position, opts) do
    with {:ok, held} <- fill(held, table, seed, position, opts), do: {:ok, {:named, name, held}}
  end

  defp fill({:chest, slots}, table, seed, position, opts) do
    with {:ok, slots} <- roll(slots, table, seed, position, opts), do: {:ok, {:chest, slots}}
  end

  defp fill({kind, %{slots: slots} = entry}, table, seed, position, opts) do
    with {:ok, slots} <- roll(slots, table, seed, position, opts),
         do: {:ok, {kind, %{entry | slots: slots}}}
  end

  defp roll(empty, table, seed, position, opts) do
    if Loot.known?(table) do
      biome = Keyword.get(opts, :biome, fn -> nil end)
      seed = if seed == 0, do: Keyword.get(opts, :fresh, 0), else: seed

      case Loot.fill(table, seed, position,
             size: tuple_size(empty),
             luck: Keyword.get(opts, :luck, 0.0),
             biome: biome.(),
             structures: Keyword.get(opts, :structures, [{"*", nil}])
           ) do
        {:ok, slots, _} -> {:ok, Explorer.chart(slots, opts[:dimension])}
        error -> error
      end
    else
      {:ok, empty}
    end
  end

  defp seed(nil), do: {:ok, 0}
  defp seed({:long, seed}), do: {:ok, seed}
  defp seed(_), do: :error

  defp qualified(name), do: if(String.contains?(name, ":"), do: name, else: "minecraft:" <> name)
end
