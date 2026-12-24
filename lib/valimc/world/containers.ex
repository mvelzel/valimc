defmodule Valimc.World.Containers do
  @moduledoc "Region-owned container snapshots; persistent revisions fence stale views across replacement."
  alias Valimc.Data.Grid
  alias Valimc.Protocol.ItemStack

  alias Valimc.Blocks.{Brewing, Campfire, Crafter, Holders}
  alias Valimc.World.{Chunk, CookingEntry}

  # Experience orbs are entities (VMC-077h), not container state.
  defstruct sequence: 0, entries: %{}

  @max_sequence 18_446_744_073_709_551_615
  @max_entries 1024
  @contents_bytes 1_048_576
  @machines %{hopper: 5, dropper: 9, dispenser: 9}
  # Plain storage blocks (VMC-032c1): their kind and its slots, no timers.
  @storage Valimc.Blocks.Storage.sizes()
  # Item holders (VMC-032c6): slots and their kind's own fields.
  @holders Holders.sizes()
  @max_name_bytes 65_536

  def observe(%__MODULE__{entries: entries}, position),
    do: Map.fetch(entries, position)

  @doc "A joined chest's ephemeral menu or machine view, from its two owned entries."
  def chest_view([_, _] = positions, fetch) do
    entries = Enum.map(positions, fetch)

    if Enum.all?(entries, &match?(%{rows: 3, slots: slots} when tuple_size(slots) == 27, &1)) do
      view = %{
        rows: 6,
        parts: positions,
        slots: entries |> Enum.flat_map(&Tuple.to_list(&1.slots)) |> List.to_tuple(),
        revision:
          Map.new(Enum.zip(positions, entries), fn {at, entry} -> {at, entry.revision} end)
      }

      # The first half's name, else the second's (`ChestBlock`'s double
      # chest `getDisplayName`).
      case Enum.find_value(entries, &Map.get(&1, :name)) do
        nil -> {:ok, view}
        name -> {:ok, Map.put(view, :name, name)}
      end
    else
      {:error, :missing_menu_entry}
    end
  end

  @doc "The physical 27-slot replacements of a joined chest view."
  def chest_parts(%{parts: positions, slots: slots}) do
    positions
    |> Enum.with_index()
    |> Enum.map(fn {at, index} ->
      {at, slots |> Tuple.to_list() |> Enum.slice(index * 27, 27) |> List.to_tuple()}
    end)
  end

  def create(%__MODULE__{} = state, key, position, rows) when rows in 1..6 do
    create_entry(state, key, position, %{rows: rows, slots: Tuple.duplicate(nil, rows * 9)})
  end

  def create(_, _, _, _), do: {:error, :invalid_container_rows}

  @doc """
  An empty hopper, dropper or dispenser (VMC-049a): `%{kind, slots, cooldown,
  order}`, where `cooldown` is a hopper's `TransferCooldown` (-1 none) and
  `order` the revision it was created at, the order block entities tick in.
  """
  def create_machine(%__MODULE__{} = state, key, position, kind)
      when is_map_key(@machines, kind) do
    entry = %{
      kind: kind,
      slots: Tuple.duplicate(nil, @machines[kind]),
      cooldown: -1,
      order: state.sequence + 1
    }

    create_entry(state, key, position, entry)
  end

  def create_machine(_, _, _, _), do: {:error, :invalid_container_kind}

  @doc "The machine kinds and their sizes."
  def machines, do: @machines

  @doc """
  Set a machine's cooldown alone: its revision stays, as a furnace's progress
  leaves it (menus fence item identity and counts, not timers).
  """
  def put_cooldown(%__MODULE__{} = state, position, revision, cooldown)
      when is_integer(cooldown) and cooldown in -2_147_483_648..2_147_483_647 do
    case observe(state, position) do
      {:ok, %{revision: ^revision, cooldown: ^cooldown}} ->
        {:ok, state}

      {:ok, %{revision: ^revision, cooldown: _} = entry} ->
        {:ok, %{state | entries: Map.put(state.entries, position, %{entry | cooldown: cooldown})}}

      {:ok, _} ->
        {:error, :stale_container}

      :error ->
        {:error, :missing_container}
    end
  end

  @doc """
  An empty storage entry (VMC-032c1): `%{kind, slots}` for a barrel, the
  kind every plain item store without timers or a joined form shares.
  """
  def create_storage(%__MODULE__{} = state, key, position, kind)
      when is_map_key(@storage, kind),
      do:
        create_entry(state, key, position, %{
          kind: kind,
          slots: Tuple.duplicate(nil, @storage[kind])
        })

  def create_storage(_, _, _, _), do: {:error, :invalid_container_kind}

  @doc "The storage kinds and their sizes."
  def storage, do: @storage

  @doc """
  The empty entry of an owned block-entity kind (`Valimc.Blocks.block_entity/1`):
  a single chest, a furnace-family block, a machine or a storage block.
  """
  def create_owned(%__MODULE__{} = state, key, position, :chest),
    do: create(state, key, position, 3)

  def create_owned(%__MODULE__{} = state, key, position, kind) when is_map_key(@machines, kind),
    do: create_machine(state, key, position, kind)

  def create_owned(%__MODULE__{} = state, key, position, kind) when is_map_key(@storage, kind),
    do: create_storage(state, key, position, kind)

  def create_owned(%__MODULE__{} = state, key, position, kind) when is_map_key(@holders, kind),
    do: create_entry(state, key, position, Holders.new(kind))

  def create_owned(%__MODULE__{} = state, key, position, :brewing_stand),
    do: create_entry(state, key, position, %{kind: :brewing_stand, brewing: %Brewing{}})

  def create_owned(%__MODULE__{} = state, key, position, :campfire),
    do: create_entry(state, key, position, %{kind: :campfire, campfire: %Campfire{}})

  def create_owned(%__MODULE__{} = state, key, position, :crafter),
    do: create_entry(state, key, position, Crafter.new())

  def create_owned(%__MODULE__{} = state, key, position, kind),
    do: create_cooking(state, key, position, kind)

  @doc """
  A crafter's next fields (VMC-032c6e: its slots, disabled slots and
  crafting ticks), fenced on `revision`. Its crafting ticks alone keep the
  revision; anything a menu shows bumps it.
  """
  def replace_crafter(%__MODULE__{} = state, position, revision, %{kind: :crafter} = crafter) do
    with {:ok, %{revision: ^revision, kind: :crafter} = entry} <- observe(state, position),
         true <- Crafter.valid?(crafter) and valid_slots?(crafter.slots) do
      next = Map.merge(entry, Map.take(crafter, [:slots, :disabled, :ticks]))

      if Map.delete(next, :ticks) == Map.delete(entry, :ticks),
        do: {:ok, %{state | entries: Map.put(state.entries, position, next)}, next},
        else: change(state, position, next)
    else
      :error -> {:error, :missing_container}
      {:ok, _} -> {:error, :stale_container}
      false -> {:error, :invalid_container_contents}
    end
  end

  def replace_crafter(_, _, _, _), do: {:error, :invalid_container_contents}

  @doc """
  A campfire's next state (VMC-032c6d), fenced on `revision`. Its slots
  changing bumps the revision; its progress alone keeps it, as a furnace's
  does.
  """
  def replace_campfire(%__MODULE__{} = state, position, revision, %Campfire{} = campfire) do
    with {:ok, %{revision: ^revision, campfire: old} = entry} <- observe(state, position),
         true <- Campfire.valid?(campfire) and valid_slots?(campfire.slots) do
      next = %{entry | campfire: campfire}

      if old.slots == campfire.slots,
        do: {:ok, %{state | entries: Map.put(state.entries, position, next)}, next},
        else: change(state, position, next)
    else
      :error -> {:error, :missing_container}
      {:ok, _} -> {:error, :stale_container}
      false -> {:error, :invalid_container_contents}
    end
  end

  def replace_campfire(_, _, _, _), do: {:error, :invalid_container_contents}

  @doc """
  The owned block entities of `chunk` whose chunk data carries a tag, as
  `{position, type, tag}` for chunk packets. `block_of` reads a position's
  block state.
  """
  def chunk_entities(%__MODULE__{entries: entries}, chunk, block_of) do
    for {{x, _, z} = position, %{kind: kind} = entry}
        when kind in [:campfire, :decorated_pot, :shelf] <- entries,
        Grid.chunk_key(x, z) == chunk,
        {type, tag} <- [update(entry, block_of.(position))],
        do: {position, type, tag}
  end

  @doc """
  What clients see of an entry whose block is `block`, `{type, tag}`
  (`getUpdateTag`): a campfire's and a shelf's items, a pot's sides and item;
  nil for one that shows nothing.
  """
  def update(%{kind: kind} = entry, block) when kind in [:campfire, :decorated_pot, :shelf] do
    with ^kind <- Valimc.Blocks.block_entity(block),
         tag when tag != nil <- update_tag(entry),
         do: {Valimc.Blocks.BlockEntityTypes.type_id(block), tag},
         else: (_ -> nil)
  end

  def update(_, _), do: nil

  defp update_tag(%{campfire: campfire}), do: Campfire.update_tag(campfire)
  defp update_tag(%{align: align, slots: slots}), do: Valimc.Blocks.Shelf.update_tag(slots, align)

  defp update_tag(%{sides: sides, slots: {item}}) do
    tag = Valimc.Blocks.DecoratedPot.update_tag(item, sides)
    tag && IO.iodata_to_binary(Valimc.Data.NBT.encode(tag))
  end

  @doc """
  A brewing stand's next state (VMC-034o), fenced on `revision`. Its slots
  changing bumps the revision; its times alone keep it, as a furnace's
  progress does.
  """
  def replace_brewing(%__MODULE__{} = state, position, revision, %Brewing{} = brewing) do
    with {:ok, %{revision: ^revision, brewing: old} = entry} <- observe(state, position),
         true <- Brewing.valid?(brewing) and valid_slots?(brewing.slots) do
      next = %{entry | brewing: brewing}

      if old.slots == brewing.slots,
        do: {:ok, %{state | entries: Map.put(state.entries, position, next)}, next},
        else: change(state, position, next)
    else
      :error -> {:error, :missing_container}
      {:ok, _} -> {:error, :stale_container}
      false -> {:error, :invalid_container_contents}
    end
  end

  def replace_brewing(_, _, _, _), do: {:error, :invalid_container_contents}

  @doc """
  An item holder's next entry (VMC-032c6), fenced on `revision`: its slots
  and its kind's own fields (`Valimc.Blocks.Holders`) from `next`. A change
  of its slots, or any change when `bump` (a decorated pot's sides, a
  jukebox's disc and song), bumps the revision; a jukebox song's ticks alone
  keep it, as a furnace's progress does.
  """
  def put_holder(%__MODULE__{} = state, position, revision, next, bump \\ true) do
    with {:ok, %{revision: ^revision, kind: kind, slots: old} = entry} <- observe(state, position),
         true <- is_map_key(@holders, kind),
         fields = Map.take(next, [:slots | Holders.fields(kind)]),
         updated = Map.merge(entry, fields),
         true <-
           Holders.valid?(updated) and tuple_size(updated.slots) == tuple_size(old) and
             valid_slots?(updated.slots) do
      cond do
        updated == entry ->
          {:ok, state, entry}

        bump or updated.slots != old ->
          change(state, position, updated)

        true ->
          {:ok, %{state | entries: Map.put(state.entries, position, updated)}, updated}
      end
    else
      :error -> {:error, :missing_container}
      {:ok, %{revision: ^revision}} -> {:error, :invalid_container_contents}
      {:ok, _} -> {:error, :stale_container}
      false -> {:error, :invalid_container_contents}
    end
  end

  @doc "The item holder kinds and their sizes."
  def holders, do: @holders

  def create_cooking(%__MODULE__{} = state, key, position, kind) do
    with {:ok, entry} <- CookingEntry.new(kind),
         do: create_entry(state, key, position, entry)
  end

  @tags [:name, :lock, :components]

  @doc """
  The entry at `position` with `tags`' `:name`, `:lock` and `:components`, and
  without what they leave out. A name (vanilla's `CustomName`, VMC-032c5) is a text
  component tag from a placed item's `minecraft:custom_name`, shown as its
  menu's title and copied into its block loot; a lock (VMC-051f2) is
  `Valimc.Blocks.Lock`'s; the components are the compound of those its placed
  item had and nothing reads (a pot's name), for a pick and the world.
  """
  def put_tags(%__MODULE__{} = state, position, revision, tags) do
    with {:ok, %{revision: ^revision} = entry} <- observe(state, position),
         true <- not is_map_key(tags, :name) or valid_name?(tags.name) do
      change(
        state,
        position,
        entry |> Map.drop(@tags) |> Map.merge(Map.take(tags, @tags))
      )
    else
      :error -> {:error, :missing_container}
      {:ok, _} -> {:error, :stale_container}
      false -> {:error, :invalid_container_name}
    end
  end

  @doc "Whether `name` is a text component an entry can hold and send."
  def valid_name?(name) do
    byte_size(IO.iodata_to_binary(Valimc.Text.Codec.encode(name))) in 1..@max_name_bytes
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def replace_cooking(%__MODULE__{} = state, position, revision, cooking, recipes) do
    with {:ok, %{revision: ^revision, cooking: _} = entry} <- observe(state, position),
         next = %{entry | cooking: cooking, recipes: recipes},
         true <- CookingEntry.valid?(next) do
      change(state, position, next)
    else
      :error -> {:error, :missing_container}
      {:ok, _} -> {:error, :stale_container}
      false -> {:error, :invalid_cooking_entry}
    end
  end

  defp create_entry(state, key, position, entry) do
    cond do
      not owned?(key, position) -> {:error, :invalid_container_position}
      Map.has_key?(state.entries, position) -> {:error, :container_exists}
      map_size(state.entries) >= @max_entries -> {:error, :container_limit}
      true -> change(state, position, entry)
    end
  end

  def replace(%__MODULE__{} = state, position, revision, slots) do
    with {:ok, %{revision: ^revision, slots: old} = entry} <- observe(state, position),
         true <- tuple_size(old) == tuple_size(slots) and valid_slots?(slots) do
      change(state, position, %{entry | slots: slots})
    else
      :error -> {:error, :missing_container}
      {:ok, _} -> {:error, :stale_container}
      false -> {:error, :invalid_container_contents}
    end
  end

  def remove(%__MODULE__{} = state, position, revision) do
    case observe(state, position) do
      {:ok, %{revision: ^revision} = entry} when state.sequence < @max_sequence ->
        {:ok,
         %{state | sequence: state.sequence + 1, entries: Map.delete(state.entries, position)},
         entry}

      {:ok, %{revision: ^revision}} ->
        {:error, :container_sequence_exhausted}

      {:ok, _} ->
        {:error, :stale_container}

      :error ->
        {:error, :missing_container}
    end
  end

  defp change(%{sequence: sequence} = state, position, entry) when sequence < @max_sequence do
    entry = Map.put(entry, :revision, sequence + 1)

    {:ok, %{state | sequence: sequence + 1, entries: Map.put(state.entries, position, entry)},
     entry}
  end

  defp change(_, _, _), do: {:error, :container_sequence_exhausted}

  @doc """
  Whether a container may hold `slots`: stacks the client and a restart read
  back as they are, no encodable air or noncanonical value, within vanilla's
  largest component budget.
  """
  def valid_slots?(slots) when is_tuple(slots) and tuple_size(slots) in 1..54 do
    size =
      for stack <- Tuple.to_list(slots), stack != nil, reduce: 0 do
        size ->
          bytes = stack |> ItemStack.encode() |> IO.iodata_to_binary()
          {:ok, ^stack} = ItemStack.decode(bytes)
          size + byte_size(bytes)
      end

    size <= @contents_bytes
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def valid_slots?(_), do: false

  defp owned?({_, _} = key, {x, y, z}) when is_integer(x) and is_integer(y) and is_integer(z),
    do:
      region?(key) and x in -2_147_483_648..2_147_483_647 and
        z in -2_147_483_648..2_147_483_647 and Chunk.valid_y?(y) and
        Grid.region_key(Grid.chunk_key(x, z)) == key

  defp owned?(_, _), do: false

  defp region?({x, z}),
    do:
      is_integer(x) and x in -2_147_483_648..2_147_483_647 and is_integer(z) and
        z in -2_147_483_648..2_147_483_647
end
