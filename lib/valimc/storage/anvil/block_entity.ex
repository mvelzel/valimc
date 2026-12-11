defmodule Valimc.Storage.Anvil.BlockEntity do
  @moduledoc """
  Vanilla block entities (a chunk's `block_entities` compounds) as ValiMC holds
  them (VMC-021e1).

  ValiMC owns single chests, the furnace family, hoppers, droppers,
  dispensers and barrels (`Valimc.World.Containers`). One whose compound holds only what
  ValiMC models (`Items`, for furnaces the cooking times, speed and
  `RecipesUsed`, for hoppers `TransferCooldown`) becomes an owned
  container. Every other block entity is preserved as its compound
  (`Valimc.World.BlockEntities`): it renders through vanilla's update tag, stays
  for export, and its block refuses interactions ValiMC cannot perform. That
  includes chests and furnaces with a custom name, lock, unrolled loot table or
  items with components ValiMC cannot hold ("locked" containers); a single
  chest with only an unrolled loot table unpacks in play (VMC-072b).

  As vanilla's `LevelChunk` does, a compound whose `id` is not the type the block
  at its position creates is dropped.
  """
  alias Valimc.Blocks.Cooking
  alias Valimc.Blocks.BlockEntityTypes
  alias Valimc.Blocks.CookingBlocks
  alias Valimc.Protocol.{ItemData, ItemStack}
  alias Valimc.World.CookingEntry

  @chest_fields ~w(id x y z keepPacked Items CustomName)
  @cooking_fields @chest_fields ++
                    ~w(cooking_time_spent cooking_total_time lit_time_remaining lit_total_time speed_multiplier RecipesUsed)
  @hopper_fields @chest_fields ++ ~w(TransferCooldown)
  @brewing_fields @chest_fields ++ ~w(BrewTime total_brew_time Fuel total_fuel speed_multiplier)
  @metadata ~w(id x y z keepPacked)
  @campfire_fields @metadata ++ ~w(Items CookingTimes CookingTotalTimes)
  @crafter_fields @chest_fields ++ ~w(crafting_ticks_remaining disabled_slots triggered)
  @lectern_fields @metadata ++ ~w(Book Page)
  @storage Valimc.Blocks.Storage.sizes()

  @doc """
  A block entity's position as vanilla's `BlockEntity.getPosFromTag` reads it
  (missing coordinates are 0; one filed in another chunk moves to the same
  offset in this chunk), with the compound's coordinates set to it.
  """
  def position({:compound, fields}, {cx, cz}) do
    [x, y, z] =
      for key <- ["x", "y", "z"] do
        case fields[key] do
          {:int, value} -> value
          _ -> 0
        end
      end

    {x, z} =
      if Integer.floor_div(x, 16) == cx and Integer.floor_div(z, 16) == cz,
        do: {x, z},
        else: {cx * 16 + Integer.mod(x, 16), cz * 16 + Integer.mod(z, 16)}

    fields = Map.merge(fields, %{"x" => {:int, x}, "y" => {:int, y}, "z" => {:int, z}})
    {{x, y, z}, {:compound, fields}}
  end

  @doc """
  `{:ok, position, held}` for a block entity compound at a block state, where
  `held` is `{:chest, slots}`, `{:cooking, entry}`, `{:machine, entry}`,
  `{:storage, entry}`, `{:brewing, brewing}`, `{:campfire, campfire}`,
  `{:crafter, entry}`, `{:lectern, entry}` (a holder entry, VMC-032c6c), one
  of those named as
  `{:named, name, held}`, or `{:preserved, type_id}`;
  `{:drop, reason}` when vanilla would not load it.
  """
  def convert({:compound, fields} = tag, state) do
    with {:int, x} <- fields["x"],
         {:int, y} <- fields["y"],
         {:int, z} <- fields["z"],
         {:string, name} <- fields["id"] do
      type = BlockEntityTypes.type_id(state)

      cond do
        type == nil -> {:drop, :no_block_entity}
        BlockEntityTypes.type_named(qualified(name)) != type -> {:drop, :wrong_type}
        true -> {:ok, {x, y, z}, held(tag, state, type)}
      end
    else
      _ -> {:drop, :invalid_block_entity}
    end
  end

  def convert(_, _), do: {:drop, :invalid_block_entity}

  defp held({:compound, fields}, state, type) do
    owned =
      case Valimc.Blocks.block_entity(state) do
        :chest -> chest(fields)
        nil -> :error
        kind when kind in [:hopper, :dropper, :dispenser] -> machine(fields, kind)
        kind when is_map_key(@storage, kind) -> storage(fields, kind)
        :brewing_stand -> brewing(fields)
        :campfire -> campfire(fields)
        :crafter -> crafter(fields)
        :lectern -> lectern(fields)
        kind -> cooking(fields, kind, CookingBlocks.kind(state))
      end

    case {owned, name(fields["CustomName"])} do
      {{:ok, held}, {:ok, nil}} -> held
      {{:ok, held}, {:ok, name}} -> {:named, name, held}
      _ -> {:preserved, type}
    end
  end

  # `CustomName`, a text component (`parseCustomNameSafe`): one ValiMC cannot
  # hold keeps the block entity preserved.
  defp name(nil), do: {:ok, nil}

  defp name(tag),
    do: if(Valimc.World.Containers.valid_name?(tag), do: {:ok, tag}, else: :error)

  defp chest(fields) do
    with true <- only?(fields, @chest_fields),
         {:ok, slots} <- items(fields["Items"], 27) do
      {:ok, {:chest, slots}}
    else
      _ -> :error
    end
  end

  # A hopper, dropper or dispenser (VMC-049a): its items and a hopper's cooldown.
  defp machine(fields, kind) do
    size = Map.fetch!(Valimc.World.Containers.machines(), kind)

    with true <- only?(fields, if(kind == :hopper, do: @hopper_fields, else: @chest_fields)),
         {:ok, slots} <- items(fields["Items"], size) do
      cooldown =
        case fields["TransferCooldown"] do
          {:int, cooldown} -> cooldown
          nil -> -1
        end

      {:ok, {:machine, %{kind: kind, slots: slots, cooldown: cooldown}}}
    else
      _ -> :error
    end
  end

  # A barrel (VMC-032c1): its items.
  defp storage(fields, kind) do
    with true <- only?(fields, @chest_fields),
         {:ok, slots} <- items(fields["Items"], Map.fetch!(@storage, kind)) do
      {:ok, {:storage, %{kind: kind, slots: slots}}}
    else
      _ -> :error
    end
  end

  # A brewing stand (VMC-034o, `loadAdditional`): its items, times and speed;
  # the brew's ingredient is its ingredient slot's item.
  defp brewing(fields) do
    with true <- only?(fields, @brewing_fields),
         {:ok, slots} <- items(fields["Items"], 5) do
      number = fn name, default ->
        case fields[name] do
          {_, value} when is_integer(value) -> max(value, 0)
          _ -> default
        end
      end

      speed =
        case fields["speed_multiplier"] do
          {:float, <<value::float-32>>} -> value
          _ -> 1.0
        end

      brew = number.("BrewTime", 0)

      brewing = %Valimc.Blocks.Brewing{
        slots: slots,
        brew_time: brew,
        total_brew_time: number.("total_brew_time", 400),
        fuel: number.("Fuel", 0),
        total_fuel: number.("total_fuel", 20),
        speed: speed,
        ingredient: if(brew > 0 and elem(slots, 3), do: elem(slots, 3).item_id)
      }

      if Valimc.Blocks.Brewing.valid?(brewing), do: {:ok, {:brewing, brewing}}, else: :error
    else
      _ -> :error
    end
  end

  # A campfire (VMC-032c6d, `loadAdditional`): its items and each slot's
  # progress and total; a missing array reads as zeros, a short one fills
  # its first slots.
  defp campfire(fields) do
    with true <- only?(fields, @campfire_fields),
         {:ok, slots} <- items(fields["Items"], 4),
         {:ok, progress} <- four(fields["CookingTimes"]),
         {:ok, totals} <- four(fields["CookingTotalTimes"]) do
      campfire = %Valimc.Blocks.Campfire{slots: slots, progress: progress, totals: totals}
      if Valimc.Blocks.Campfire.valid?(campfire), do: {:ok, {:campfire, campfire}}, else: :error
    else
      _ -> :error
    end
  end

  # A crafter (VMC-032c6e, `loadAdditional`): its items, crafting ticks and
  # the disabled slots that are empty; `triggered` is its block state's.
  defp crafter(fields) do
    with true <- only?(fields, @crafter_fields),
         {:ok, slots} <- items(fields["Items"], 9),
         {:ok, ticks} <- int_or(fields["crafting_ticks_remaining"], 0),
         {:ok, _} <- int_or(fields["triggered"], 0),
         {:ok, disabled} <- int_list(fields["disabled_slots"]) do
      crafter =
        Enum.reduce(
          disabled,
          %{Valimc.Blocks.Crafter.new() | slots: slots, ticks: ticks},
          &Valimc.Blocks.Crafter.set_slot_state(&2, &1, false)
        )

      if Valimc.Blocks.Crafter.valid?(crafter), do: {:ok, {:crafter, crafter}}, else: :error
    else
      _ -> :error
    end
  end

  # A lectern (VMC-032c6c, `loadAdditional`): its book and the page, clamped
  # to the book's pages as `Mth.clamp` does (-1 for a book without pages).
  defp lectern(fields) do
    alias Valimc.Blocks.Lectern

    with true <- only?(fields, @lectern_fields),
         {:ok, book} <- book(fields["Book"]) do
      page =
        case {book, fields["Page"]} do
          {nil, _} -> 0
          {_, {:int, page}} -> Lectern.clamp(page, Lectern.pages(book))
          _ -> Lectern.clamp(0, Lectern.pages(book))
        end

      entry = %{kind: :lectern, slots: {book}, page: page}
      if Valimc.Blocks.Holders.valid?(entry), do: {:ok, {:lectern, entry}}, else: :error
    else
      _ -> :error
    end
  end

  defp int_or(nil, default), do: {:ok, default}
  defp int_or({:int, value}, _default), do: {:ok, value}
  defp int_or(_, _), do: :error

  defp int_list(nil), do: {:ok, []}
  defp int_list({:int_array, bytes}), do: {:ok, for(<<v::signed-32 <- bytes>>, do: v)}
  defp int_list(_), do: :error

  defp book(nil), do: {:ok, nil}

  defp book(tag) do
    case ItemData.stack(tag) do
      # One book sits on a lectern (`consumeAndReturn(1)`).
      {:ok, %ItemStack{count: 1} = book} -> {:ok, book}
      _ -> :error
    end
  end

  defp four(nil), do: {:ok, {0, 0, 0, 0}}

  defp four({:int_array, bytes}) do
    values = for <<value::signed-32 <- bytes>>, do: value
    {:ok, (Enum.take(values, 4) ++ [0, 0, 0, 0]) |> Enum.take(4) |> List.to_tuple()}
  end

  defp four(_), do: :error

  defp cooking(fields, kind, kind), do: cooking(fields, kind)
  defp cooking(_, _, _), do: :error

  defp cooking(fields, kind) do
    with true <- only?(fields, @cooking_fields),
         {:ok, slots} <- items(fields["Items"], 3),
         {:ok, recipes} <- recipes(fields["RecipesUsed"]) do
      cooking = %Cooking{
        slots: slots,
        burn_left: int(fields["lit_time_remaining"]),
        burn_total: int(fields["lit_total_time"]),
        progress: int(fields["cooking_time_spent"]),
        total: int(fields["cooking_total_time"]),
        speed:
          case fields["speed_multiplier"] do
            {:float, <<speed::float-32>>} -> speed
            nil -> 1.0
          end
      }

      entry = %{kind: kind, revision: 1, cooking: cooking, recipes: recipes}

      case CookingEntry.encode(entry) do
        {:ok, _} -> {:ok, {:cooking, Map.delete(entry, :revision)}}
        _ -> :error
      end
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp int(nil), do: 0
  defp int({type, value}) when type in [:byte, :short, :int], do: value

  # Vanilla writes `components` on every block entity, empty when it has none.
  defp only?(fields, allowed),
    do: Enum.all?(Map.keys(without_empty_components(fields)), &(&1 in allowed))

  defp without_empty_components(%{"components" => {:compound, c}} = fields) when map_size(c) == 0,
    do: Map.delete(fields, "components")

  defp without_empty_components(fields), do: fields

  # ContainerHelper.loadAllItems: slots outside the container are ignored; a
  # later entry for a slot replaces an earlier one.
  defp items(nil, size), do: {:ok, Tuple.duplicate(nil, size)}

  defp items({:list, {:end, []}}, size), do: {:ok, Tuple.duplicate(nil, size)}

  defp items({:list, {:compound, entries}}, size) do
    Enum.reduce_while(entries, {:ok, Tuple.duplicate(nil, size)}, fn entry, {:ok, slots} ->
      case entry do
        %{"Slot" => {:byte, slot}} when slot >= 0 and slot < size ->
          case ItemData.stack({:compound, Map.delete(entry, "Slot")}) do
            {:ok, stack} -> {:cont, {:ok, put_elem(slots, slot, stack)}}
            _ -> {:halt, :error}
          end

        %{"Slot" => {:byte, _}} ->
          {:cont, {:ok, slots}}

        _ ->
          {:halt, :error}
      end
    end)
  end

  defp items(_, _), do: :error

  defp recipes(nil), do: {:ok, %{}}

  defp recipes({:compound, used}) do
    if Enum.all?(used, &match?({_, {:int, n}} when n > 0, &1)),
      do: {:ok, Map.new(used, fn {key, {:int, n}} -> {qualified(key), n} end)},
      else: :error
  end

  defp recipes(_), do: :error

  @doc """
  The tag vanilla's `getUpdateTag` sends for a preserved block entity (chunk
  packets and block entity updates), derived from its stored compound as each
  type's override builds it: nothing by default, the custom data
  (`saveCustomOnly`), custom data and components (`saveWithoutMetadata`), or a
  type's own fields. `ExtractUpdateTags` in the oracle checks every type.
  """
  def update_tag("minecraft:" <> type, {:compound, fields}) do
    custom = Map.drop(fields, ["components" | @metadata])

    case type do
      "banner" ->
        {:compound, Map.drop(fields, @metadata)}

      type
      when type in ~w(beacon conduit creaking_heart decorated_pot jigsaw sign hanging_sign skull structure_block test_block test_instance_block end_gateway) ->
        {:compound, custom}

      "mob_spawner" ->
        {:compound, Map.delete(custom, "SpawnPotentials")}

      type when type in ~w(campfire shelf) ->
        items = Map.get(fields, "Items", {:list, {:end, []}})

        {:compound,
         if(type == "shelf",
           do: %{
             "Items" => items,
             "align_items_to_bottom" => Map.get(fields, "align_items_to_bottom", {:byte, 0})
           },
           else: %{"Items" => items}
         )}

      "brushable_block" ->
        {:compound, Map.take(fields, ["hit_direction", "item"])}

      "trial_spawner" ->
        {:compound, Map.take(fields, ["spawn_data"])}

      "vault" ->
        {:compound, Map.take(fields, ["shared_data"])}

      _ ->
        {:compound, %{}}
    end
  end

  @doc "Removing the block would lose data its compound holds (custom fields or components)."
  def holds_data?({:compound, fields}),
    do: map_size(Map.drop(without_empty_components(fields), @metadata)) > 0

  @doc "An owned chest's or furnace's compound for a world file (export), with its `CustomName`."
  def container_tag(position, type, %{name: name} = entry) do
    {:compound, fields} = container_tag(position, type, Map.delete(entry, :name))
    {:compound, Map.put(fields, "CustomName", name)}
  end

  # An item holder (VMC-032c6) saves its own fields, as its block entity's
  # `saveAdditional` does: a pot its `sherds` and `item`, a jukebox its
  # `RecordItem` and, playing, `ticks_since_song_started`, a chiseled
  # bookshelf its `Items` and `last_interacted_slot`, a shelf its `Items` and
  # `align_items_to_bottom`, a lectern with a book its `Book` and `Page`.
  def container_tag({x, y, z}, type, %{kind: kind} = entry)
      when kind in [:decorated_pot, :jukebox, :chiseled_bookshelf, :shelf, :lectern] do
    {:compound,
     Map.merge(
       %{
         "id" => {:string, type},
         "x" => {:int, x},
         "y" => {:int, y},
         "z" => {:int, z},
         "keepPacked" => {:byte, 0}
       },
       holder_fields(entry)
     )}
  end

  # A crafter (VMC-032c6e, `saveAdditional`); `triggered` comes from its
  # block state, which the export passes along.
  def container_tag({x, y, z}, type, %{kind: :crafter, slots: slots} = entry) do
    disabled = for slot <- 0..8, Valimc.Blocks.Crafter.disabled?(entry.disabled, slot), do: slot

    {:compound,
     %{
       "id" => {:string, type},
       "x" => {:int, x},
       "y" => {:int, y},
       "z" => {:int, z},
       "keepPacked" => {:byte, 0},
       "Items" => slot_list(slots),
       "crafting_ticks_remaining" => {:int, entry.ticks},
       "disabled_slots" => {:int_array, for(v <- disabled, into: <<>>, do: <<v::signed-32>>)},
       "triggered" => {:int, if(Map.get(entry, :triggered, false), do: 1, else: 0)}
     }}
  end

  def container_tag({x, y, z}, type, %{slots: slots} = entry) do
    fields = %{
      "id" => {:string, type},
      "x" => {:int, x},
      "y" => {:int, y},
      "z" => {:int, z},
      "keepPacked" => {:byte, 0},
      "Items" => slot_list(slots)
    }

    case entry do
      %{kind: :hopper, cooldown: cooldown} ->
        {:compound, Map.put(fields, "TransferCooldown", {:int, cooldown})}

      _ ->
        {:compound, fields}
    end
  end

  def container_tag({x, y, z}, type, %{campfire: campfire}) do
    ints = fn values ->
      {:int_array, for(v <- Tuple.to_list(values), into: <<>>, do: <<v::signed-32>>)}
    end

    {:compound,
     %{
       "id" => {:string, type},
       "x" => {:int, x},
       "y" => {:int, y},
       "z" => {:int, z},
       "keepPacked" => {:byte, 0},
       "Items" => slot_list(campfire.slots),
       "CookingTimes" => ints.(campfire.progress),
       "CookingTotalTimes" => ints.(campfire.totals)
     }}
  end

  def container_tag({x, y, z}, type, %{brewing: brewing}) do
    {:compound,
     %{
       "id" => {:string, type},
       "x" => {:int, x},
       "y" => {:int, y},
       "z" => {:int, z},
       "keepPacked" => {:byte, 0},
       "Items" => slot_list(brewing.slots),
       "BrewTime" => {:int, brewing.brew_time},
       "total_brew_time" => {:int, brewing.total_brew_time},
       "Fuel" => {:int, brewing.fuel},
       "total_fuel" => {:int, brewing.total_fuel},
       "speed_multiplier" => {:float, <<brewing.speed::float-32>>}
     }}
  end

  def container_tag({x, y, z}, type, %{cooking: cooking, recipes: recipes}) do
    {:compound,
     %{
       "id" => {:string, type},
       "x" => {:int, x},
       "y" => {:int, y},
       "z" => {:int, z},
       "keepPacked" => {:byte, 0},
       "Items" => slot_list(cooking.slots),
       "cooking_time_spent" => {:int, cooking.progress},
       "cooking_total_time" => {:int, cooking.total},
       "lit_time_remaining" => {:int, cooking.burn_left},
       "lit_total_time" => {:int, cooking.burn_total},
       "speed_multiplier" => {:float, <<cooking.speed::float-32>>},
       "RecipesUsed" => {:compound, Map.new(recipes, fn {key, n} -> {key, {:int, n}} end)}
     }}
  end

  defp holder_fields(%{kind: :decorated_pot, slots: {item}, sides: sides}) do
    case Valimc.Blocks.DecoratedPot.update_tag(item, sides) do
      nil -> %{}
      {:compound, fields} -> fields
    end
  end

  defp holder_fields(%{kind: :jukebox, slots: {disc}, song: song}) do
    %{}
    |> then(&if(disc, do: Map.put(&1, "RecordItem", ItemData.tag(disc)), else: &1))
    |> then(fn fields ->
      case song do
        {_, ticks} -> Map.put(fields, "ticks_since_song_started", {:long, ticks})
        nil -> fields
      end
    end)
  end

  defp holder_fields(%{kind: :chiseled_bookshelf, slots: slots, last: last}),
    do: %{"Items" => slot_list(slots), "last_interacted_slot" => {:int, last}}

  defp holder_fields(%{kind: :shelf, slots: slots, align: align}),
    do: %{
      "Items" => slot_list(slots),
      "align_items_to_bottom" => {:byte, if(align, do: 1, else: 0)}
    }

  defp holder_fields(%{kind: :lectern, slots: {nil}}), do: %{}

  defp holder_fields(%{kind: :lectern, slots: {book}, page: page}),
    do: %{"Book" => ItemData.tag(book), "Page" => {:int, page}}

  defp slot_list(slots) do
    slots
    |> Tuple.to_list()
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {nil, _} ->
        []

      {%ItemStack{} = stack, slot} ->
        {:compound, item} = ItemData.tag(stack)
        [{:compound, Map.put(item, "Slot", {:byte, slot})}]
    end)
    |> Valimc.Data.NBT.list()
  end

  defp qualified("minecraft:" <> _ = name), do: name
  defp qualified(name), do: if(String.contains?(name, ":"), do: name, else: "minecraft:" <> name)
end
