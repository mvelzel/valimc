defmodule Valimc.Blocks.Lock do
  @moduledoc """
  The lock of a container or a beacon (`LockCode`, VMC-051f2): an item
  predicate that the main hand's stack passes to open it. Hoppers, droppers and
  breaking the block ignore it.

  A lock is held as its data form, the `lock` field of the block entity's
  compound. One that asks for what ValiMC does not test (a partial predicate of
  `@untested`, a component its stacks cannot hold) stays and opens for nobody.
  """
  alias Valimc.Data.NBT

  alias Valimc.Protocol.{
    ComponentSchema,
    Enchantments,
    ItemData,
    ItemStack,
    ItemTypes,
    Registries
  }

  alias Valimc.Text.{Codec, Reader, Snbt}

  @component "minecraft:lock"
  @item {:registry, "minecraft:item"}
  @enchanted ["minecraft:enchantments", "minecraft:stored_enchantments"]
  @any %{"min" => nil, "max" => nil}
  @enchantments {:list,
                 {:record,
                  [
                    {"enchantments", {:optional, {:holder_set, "minecraft:enchantment"}}},
                    {"levels", :int_bounds, @any}
                  ]}, :infinity}
  @damage {:record, [{"durability", :int_bounds, @any}, {"damage", :int_bounds, @any}]}
  # `DataComponentPredicates` that nothing here tests.
  @untested Enum.map(
              ~w(potion_contents container bundle_contents firework_explosion fireworks
                 writable_book_content written_book_content attribute_modifiers trim
                 jukebox_playable villager/variant),
              &("minecraft:" <> &1)
            )

  @doc """
  The lock a compound's `lock` field is (`LockCode.fromTag`), as vanilla writes
  it again: nil for none. What of it does not read is left out, the rest stays,
  as a codec's partial result; an empty one stays too, and anything opens it.
  """
  def read({:compound, fields}) do
    {:compound,
     for(
       {name, tag} <- fields,
       tag = field(name, tag),
       tag not in [nil, {:compound, %{}}],
       into: %{},
       do: {name, tag}
     )}
  end

  def read(_), do: nil

  defp field("items", {:list, _} = list) do
    case for(tag <- NBT.items(list), name = again(@item, tag), name != nil, do: name) do
      [one] -> one
      names -> NBT.list(names)
    end
  end

  defp field("items", tag), do: again({:holder_set, "minecraft:item"}, tag)
  defp field("count", tag), do: again(:int_bounds, tag)

  defp field("components", {:compound, values}) do
    named(values, fn name, tag ->
      try do
        written(name, ItemData.component_tag(name, ItemData.component_value(name, tag)))
      catch
        {:component_error, :unsupported_component} -> tag
      end
    end)
  end

  defp field("predicates", {:compound, values}), do: named(values, &predicate/2)
  defp field(_, _), do: nil

  defp written(name, tag) when name in ["minecraft:custom_name", "minecraft:item_name"] do
    {:ok, text} = Codec.canonical(tag)
    text
  end

  defp written(_name, tag), do: tag

  # The entries that read, by the full name of their component.
  defp named(values, read) do
    {:compound,
     for(
       {name, tag} <- values,
       {name, tag} <- [entry(name, tag, read)],
       into: %{},
       do: {name, tag}
     )}
  end

  defp entry(name, tag, read) do
    name = ComponentSchema.from_tag(:identifier, {:string, name})
    tag = if ItemTypes.component_id(name), do: read.(name, tag)
    if tag, do: {name, tag}
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp predicate("minecraft:damage", {:compound, fields}),
    do: bounds(fields, ["damage", "durability"])

  defp predicate(name, {:list, _} = list) when name in @enchanted do
    for {:compound, fields} <- NBT.items(list) do
      {:compound, levels} = bounds(fields, ["levels"])
      set = again({:holder_set, "minecraft:enchantment"}, fields["enchantments"])
      {:compound, if(set, do: Map.put(levels, "enchantments", set), else: levels)}
    end
    |> NBT.list()
  end

  # `TagParser.LENIENT_CODEC`: a compound or its text, written as text.
  defp predicate("minecraft:custom_data", tag) do
    {:compound, _} = data = data(tag)
    {:string, Snbt.to_string(data)}
  end

  defp predicate(name, tag) when name in @untested, do: tag
  defp predicate(_name, {:compound, _}), do: {:compound, %{}}

  defp bounds(fields, names) do
    {:compound,
     for(name <- names, tag = again(:int_bounds, fields[name]), into: %{}, do: {name, tag})}
  end

  # A value read and written again, or nil.
  defp again(_schema, nil), do: nil

  defp again(schema, tag) do
    tag = ComponentSchema.to_tag(schema, ComponentSchema.from_tag(schema, tag))
    if tag != {:compound, %{}}, do: tag
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  @doc "Whether there is a lock that asks for anything (`isLocked`)."
  def locked?(lock), do: lock not in [nil, {:compound, %{}}]

  @doc "Whether a player in `mode` with `stack` (or nil) in the main hand opens `lock` (`canUnlock`)."
  def opens?(nil, _mode, _stack), do: true
  def opens?(_lock, :spectator, _stack), do: true

  def opens?(lock, _mode, stack) do
    ItemData.component_value(@component, lock) |> passes?(stack)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp passes?(lock, stack) do
    item?(lock["items"], stack) and within?(lock["count"], if(stack, do: stack.count, else: 0)) and
      Enum.all?(lock["components"], &exact?(&1, stack)) and
      Enum.all?(partial(lock["predicates"]), &partial?(&1, stack))
  end

  defp item?(nil, _stack), do: true
  defp item?({:tag, tag}, stack), do: id(stack) in Registries.members("minecraft:item", tag)
  defp item?(names, stack), do: id(stack) in Enum.map(names, &ItemTypes.id/1)

  defp id(nil), do: ItemTypes.id("minecraft:air")
  defp id(stack), do: stack.item_id

  defp within?(%{"min" => min, "max" => max}, value),
    do: (min == nil or value >= min) and (max == nil or value <= max)

  defp exact?({name, value}, stack) do
    held = component(stack, name)

    held != nil and
      ItemStack.component_identity(name, held) == ItemStack.component_identity(name, value)
  end

  defp partial({:compound, predicates}), do: predicates

  defp partial?({name, tag}, stack) do
    case ComponentSchema.from_tag(:identifier, {:string, name}) do
      "minecraft:damage" ->
        bounds = ComponentSchema.from_tag(@damage, tag)

        case component(stack, "minecraft:damage") do
          nil ->
            false

          damage ->
            within?(bounds["damage"], damage) and
              within?(
                bounds["durability"],
                (component(stack, "minecraft:max_damage") || 0) - damage
              )
        end

      name when name in @enchanted ->
        case component(stack, name) do
          nil ->
            false

          held ->
            @enchantments |> ComponentSchema.from_tag(tag) |> Enum.all?(&enchanted?(&1, held))
        end

      "minecraft:custom_data" ->
        NBT.contains?(component(stack, "minecraft:custom_data") || {:compound, %{}}, data(tag))

      name when name in @untested ->
        false

      name ->
        component(stack, name) != nil
    end
  end

  defp enchanted?(%{"enchantments" => nil, "levels" => levels}, held),
    do: Enum.any?(held, fn {_, level} -> within?(levels, level) end)

  defp enchanted?(%{"enchantments" => set, "levels" => levels}, held) do
    names =
      case set do
        {:tag, tag} -> Enum.map(Registries.members("minecraft:enchantment", tag), &enchantment/1)
        names -> names
      end

    Enum.any?(names, &(Map.get(held, &1, 0) > 0 and within?(levels, held[&1])))
  end

  defp enchantment(id), do: Enchantments.name(id)

  defp data({:compound, _} = tag), do: tag

  defp data({:string, text}) do
    {tag, _} = Snbt.parse(Reader.new(text))
    tag
  end

  defp component(nil, _name), do: nil
  defp component(stack, name), do: ItemStack.component(stack, name)
end
