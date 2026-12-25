defmodule Valimc.Blocks.BlockData do
  @moduledoc """
  A block as an item and an item as a block (VMC-005d): the stack a pick gives
  (`BlockState.getCloneItemStack`, `priv/registry/clone_items.json`), and what
  a block entity and its item hold of each other.

  Every block entity type names its *implicit* components: those whose value
  it keeps in fields of its own (`applyImplicitComponents`,
  `collectImplicitComponents`, `removeComponentsFromTag`). All others stay in
  its `components`. Compounds are the block entity's, as
  `Valimc.Storage.Anvil.BlockEntity` reads and writes them.
  """
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.DecoratedPot
  alias Valimc.Data.Blocks
  alias Valimc.Data.NBT
  alias Valimc.Protocol.{ItemData, ItemStack}
  use Valimc.Data.Facts, "registry/clone_items.json"

  unless @facts["state_count"] == Blocks.state_count(),
    do: raise("Clone items of another registry")

  @runs for [first, last, item, properties] <- @facts["runs"], do: {first, last, item, properties}
  @clones @runs
          |> Enum.flat_map(fn {first, last, item, properties} ->
            List.duplicate({item, properties}, last - first + 1)
          end)
          |> List.to_tuple()
  unless tuple_size(@clones) == Blocks.state_count(), do: raise("Clone items miss states")

  @metadata ~w(id x y z keepPacked)
  @name {"minecraft:custom_name", "CustomName"}
  @lock {"minecraft:lock", "lock"}
  @items {"minecraft:container", :items}
  @loot {"minecraft:container_loot", :loot}
  @randomizable for(
                  type <- ~w(chest trapped_chest barrel shulker_box hopper dropper dispenser
                             crafter),
                  do: {type, [@name, @lock, @items, @loot]}
                )
  @base for(
          type <- ~w(furnace smoker blast_furnace brewing_stand),
          do: {type, [@name, @lock, @items]}
        )
  @implicit Map.new(
              @randomizable ++
                @base ++
                [
                  {"campfire", [@items]},
                  {"chiseled_bookshelf", [@items]},
                  {"shelf", [@items]},
                  {"decorated_pot",
                   [
                     {"minecraft:pot_decorations", "sherds"},
                     {"minecraft:container", :item},
                     @loot
                   ]},
                  {"banner", [{"minecraft:banner_patterns", "patterns"}, @name]},
                  {"skull",
                   [
                     {"minecraft:profile", "profile"},
                     {"minecraft:note_block_sound", "note_block_sound"},
                     {"minecraft:custom_name", "custom_name"}
                   ]},
                  {"beacon", [@name, @lock]},
                  {"enchanting_table", [@name]},
                  {"command_block", [@name]},
                  {"beehive", [{"minecraft:bees", "bees"}]},
                  {"sign",
                   [
                     {"minecraft:sign_text_front", "front_text"},
                     {"minecraft:sign_text_back", "back_text"},
                     {"minecraft:waxed", :waxed}
                   ]},
                  {"hanging_sign",
                   [
                     {"minecraft:sign_text_front", "front_text"},
                     {"minecraft:sign_text_back", "back_text"},
                     {"minecraft:waxed", :waxed}
                   ]}
                ],
              fn {type, rows} -> {"minecraft:" <> type, rows} end
            )
  # `BlockEntityTypes.OP_ONLY_CUSTOM_DATA`.
  @operator_data ~w(minecraft:command_block minecraft:lectern minecraft:sign
                    minecraft:hanging_sign minecraft:mob_spawner minecraft:trial_spawner)
  # Fields that go with the implicit ones (`CommandBlockEntity`).
  @discarded %{"minecraft:command_block" => ~w(conditionMet powered)}
  # What a new block entity saves that a missing field does not mean.
  @fresh %{
    "minecraft:brewing_stand" => %{"total_brew_time" => {:int, 0}, "total_fuel" => {:int, 0}}
  }
  # Types whose clone item has their components without the data asked for.
  @cloned ~w(minecraft:banner minecraft:copper_golem_statue)
  @pot "minecraft:decorated_pot"

  @doc "The id of the item a block of `state` is (`getCloneItemStack`), or nil."
  def item(state), do: elem(elem(@clones, state), 0)

  @doc """
  The stack a pick of a block of `state` gives, or nil for none: with the data
  of its block entity's compound `tag` (nil when it has none) when `data`
  (`addBlockDataToItem`).
  """
  def picked(state, tag, data) do
    type = Types.type_name(Types.type_id(state))
    held = if tag, do: components(type, tag), else: %{}

    case elem(@clones, state) do
      {nil, _} ->
        nil

      {item, properties} ->
        fixed =
          case properties do
            nil -> %{}
            properties -> %{"minecraft:block_state" => properties(properties)}
          end

        cond do
          data and tag != nil ->
            held
            |> Map.merge(fixed)
            |> Map.merge(honey(type, state))
            |> put_entity(type, tag)
            |> stack(item)

          type in @cloned ->
            stack(Map.merge(held, fixed), item)

          type == @pot ->
            stack(Map.take(held, ["minecraft:pot_decorations"]), item)

          true ->
            stack(fixed, item)
        end
    end
  end

  @doc "A hive of `state` as an item with its honey, and its bees from its compound `tag` or nil."
  def hive(state, tag) do
    type = Types.type_name(Types.type_id(state))
    held = if tag, do: components(type, tag), else: %{}
    held |> Map.merge(honey(type, state)) |> stack(item(state))
  end

  # `BeehiveBlock.getCloneItemStack` with its data.
  defp honey("minecraft:beehive", state),
    do: %{
      "minecraft:block_state" =>
        properties(%{"honey_level" => Map.new(Blocks.properties(state))["honey_level"]})
    }

  defp honey(_, _), do: %{}

  defp properties(map), do: {:compound, Map.new(map, fn {k, v} -> {k, {:string, v}} end)}

  # `BlockItem.setBlockEntityData`: what the components do not say.
  defp put_entity(components, type, {:compound, fields}) do
    gone = @metadata ++ ["components" | Enum.flat_map(implicit(type), &fields_of/1)]
    left = Map.drop(fields, gone ++ Map.get(@discarded, type, []))

    if left == %{},
      do: components,
      else:
        Map.put(
          components,
          "minecraft:block_entity_data",
          {:compound, Map.put(left, "id", {:string, type})}
        )
  end

  defp fields_of({_, :items}), do: ["Items"]
  defp fields_of({_, :item}), do: ["item"]
  defp fields_of({_, :loot}), do: ["LootTable", "LootTableSeed"]
  defp fields_of({_, :waxed}), do: ["is_waxed"]
  defp fields_of({_, field}), do: [field]

  defp stack(components, item) do
    name = Valimc.Protocol.ItemTypes.item(item)["name"]

    tag =
      {:compound,
       %{
         "id" => {:string, name},
         "count" => {:int, 1},
         "components" => {:compound, components}
       }}

    case ItemData.stack(tag) do
      {:ok, %ItemStack{} = stack} -> ItemStack.normalize(stack)
      _ -> ItemStack.new(name)
    end
  end

  @doc """
  The components of a block entity's compound, as data-format tags by name
  (`collectComponents`): those stored with it and those its fields hold. This
  is also what its block loot copies (`copy_components`).
  """
  def components(type, {:compound, fields}) do
    stored =
      case fields["components"] do
        {:compound, components} -> components
        _ -> %{}
      end

    Enum.reduce(implicit(type), stored, fn {name, field}, acc ->
      case collect(field, fields) do
        nil -> Map.delete(acc, name)
        value -> Map.put(acc, name, value)
      end
    end)
  end

  @doc "Whether a block entity of `type` has a custom name of its own (`Nameable`)."
  def named?(type) when type in ["minecraft:skull", "minecraft:command_block"], do: false
  def named?(type), do: List.keymember?(implicit(type), "minecraft:custom_name", 0)

  defp implicit(type), do: Map.get(@implicit, type, [])

  defp collect(:items, fields) do
    case fields["Items"] do
      {:list, {:compound, entries}} ->
        NBT.list(
          for %{"Slot" => {:byte, slot}} = entry <- Enum.sort_by(entries, & &1["Slot"]),
              do:
                {:compound,
                 %{"slot" => {:int, slot}, "item" => {:compound, Map.delete(entry, "Slot")}}}
        )

      _ ->
        NBT.list([])
    end
  end

  defp collect(:item, fields) do
    case fields["item"] do
      {:compound, _} = item ->
        NBT.list([{:compound, %{"slot" => {:int, 0}, "item" => item}}])

      _ ->
        NBT.list([])
    end
  end

  defp collect(:loot, fields) do
    with {:string, _} = table <- fields["LootTable"] do
      seed =
        case fields["LootTableSeed"] do
          {:long, seed} when seed != 0 -> %{"seed" => {:long, seed}}
          _ -> %{}
        end

      {:compound, Map.put(seed, "loot_table", table)}
    end
  end

  defp collect(:waxed, fields) do
    case fields["is_waxed"] do
      {:byte, value} when value != 0 -> {:compound, %{}}
      _ -> nil
    end
  end

  defp collect("sherds", fields), do: Map.get(fields, "sherds", {:compound, %{}})
  defp collect("patterns", fields), do: Map.get(fields, "patterns", NBT.list([]))
  # One that asks for nothing is no lock (`isLocked`).
  defp collect("lock", %{"lock" => {:compound, lock}}) when lock == %{}, do: nil
  defp collect(field, fields), do: fields[field]

  @doc """
  The compound a block of `state` placed at `position` from `stack` starts
  with, or nil when the stack says nothing of it: the item's block entity data,
  which only an `operator` in creative mode places on some types, then its
  components (`updateCustomBlockEntityTag`, `applyComponentsFromItemStack`).
  """
  def compound(%ItemStack{} = stack, state, {x, y, z}, operator) do
    type = Types.type_name(Types.type_id(state))

    if type == nil do
      nil
    else
      {:compound, tag} = ItemData.tag(stack)

      components =
        case tag["components"] do
          {:compound, components} -> components
          _ -> %{}
        end

      components = if type == @pot, do: sides(components, stack), else: components
      implicit = implicit(type)

      names = [
        "minecraft:block_entity_data",
        "minecraft:block_state" | Enum.map(implicit, &elem(&1, 0))
      ]

      fields =
        type
        |> custom(components["minecraft:block_entity_data"], operator)
        |> Map.drop(Enum.flat_map(implicit, &fields_of/1))

      fields =
        Enum.reduce(implicit, fields, fn {name, field}, acc ->
          apply_component(field, components[name], acc)
        end)

      # `trySaveLootTable`: contents under a loot table are not saved.
      fields =
        if is_map_key(fields, "LootTable"), do: Map.drop(fields, ["Items", "item"]), else: fields

      kept =
        Map.reject(components, fn {name, _} -> name in names or String.starts_with?(name, "!") end)

      if fields == %{} and kept == %{},
        do: nil,
        else:
          {:compound,
           Map.merge(Map.merge(Map.get(@fresh, type, %{}), fields), %{
             "id" => {:string, type},
             "x" => {:int, x},
             "y" => {:int, y},
             "z" => {:int, z},
             "components" => {:compound, kept}
           })}
    end
  end

  # The sides a pot's item has by default (bricks) are the pot's too.
  defp sides(components, stack) do
    case DecoratedPot.update_tag(nil, DecoratedPot.sides(stack)) do
      {:compound, %{"sherds" => sides}} -> Map.put(components, "minecraft:pot_decorations", sides)
      _ -> components
    end
  end

  defp custom(type, {:compound, %{"id" => {:string, type}} = fields}, operator)
       when operator or type not in @operator_data,
       do: Map.drop(fields, ["components" | @metadata])

  defp custom(_, _, _), do: %{}

  defp apply_component(_, nil, fields), do: fields

  defp apply_component(:items, {:list, {:compound, entries}}, fields) do
    items =
      for %{"slot" => {_, slot}, "item" => item} <- entries,
          {:compound, item} = counted(item),
          do: {:compound, Map.put(item, "Slot", {:byte, slot})}

    if items == [], do: fields, else: Map.put(fields, "Items", NBT.list(items))
  end

  # `ItemContainerContents.copyOne`: the first slot's.
  defp apply_component(:item, {:list, {:compound, entries}}, fields) do
    case Enum.find(entries, &match?(%{"slot" => {_, 0}}, &1)) do
      %{"item" => item} -> Map.put(fields, "item", counted(item))
      nil -> fields
    end
  end

  defp apply_component(kind, _, fields) when kind in [:items, :item], do: fields

  defp apply_component(:loot, {:compound, %{"loot_table" => table} = loot}, fields) do
    case loot["seed"] do
      {:long, seed} when seed != 0 ->
        Map.merge(fields, %{"LootTable" => table, "LootTableSeed" => {:long, seed}})

      _ ->
        Map.put(fields, "LootTable", table)
    end
  end

  defp apply_component(:loot, _, fields), do: fields
  defp apply_component(:waxed, _, fields), do: Map.put(fields, "is_waxed", {:byte, 1})
  defp apply_component("patterns", {:list, {_, []}}, fields), do: fields
  defp apply_component("sherds", {:compound, sides}, fields) when sides == %{}, do: fields
  defp apply_component(field, value, fields), do: Map.put(fields, field, value)

  # A template's data form leaves a count of one out; a stack's does not.
  defp counted({:string, _} = id), do: counted({:compound, %{"id" => id}})
  defp counted({:compound, item}), do: {:compound, Map.put_new(item, "count", {:int, 1})}

  @doc """
  `stack`, an item dropped by the loot of a block whose block entity had
  `tag`, with the components in `include` (`copy_components`).
  """
  def copied(%ItemStack{} = stack, type, tag, include) do
    held = type |> components(tag) |> Map.take(include)

    if held == %{} do
      stack
    else
      {:compound, fields} = ItemData.tag(stack)

      merged =
        case fields["components"] do
          {:compound, own} -> Map.merge(own, held)
          _ -> held
        end

      case ItemData.stack({:compound, Map.put(fields, "components", {:compound, merged})}) do
        {:ok, %ItemStack{} = stack} -> ItemStack.normalize(stack)
        _ -> stack
      end
    end
  end

  @doc "`state` with the properties of the stack's `minecraft:block_state` that fit it."
  def placed_state(%ItemStack{} = stack, state) do
    case ItemStack.component(stack, "minecraft:block_state") do
      changes when is_map(changes) and changes != %{} ->
        name = Blocks.name(Blocks.block_id(state))
        definitions = Map.new(Blocks.definitions(name))

        fitting =
          Map.filter(changes, fn {key, value} ->
            is_map_key(definitions, key) and value in Tuple.to_list(definitions[key])
          end)

        Blocks.state(name, Map.merge(Map.new(Blocks.properties(state)), fitting))

      _ ->
        state
    end
  end
end
