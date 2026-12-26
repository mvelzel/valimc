defmodule Valimc.Blocks.Lock do
  @moduledoc """
  The lock of a container or a beacon (`LockCode`, VMC-051f2): an item
  predicate that the main hand's stack passes to open it. Hoppers, droppers and
  breaking the block ignore it.

  A lock is held as its data form, the `lock` field of the block entity's
  compound. One that asks for a component ValiMC's stacks cannot hold stays and
  opens for nobody.
  """
  alias Valimc.Data.NBT

  alias Valimc.Protocol.{
    ComponentSchema,
    ItemData,
    ItemPredicate,
    ItemTypes
  }

  alias Valimc.Text.{Codec, Reader, Snbt}

  @item {:registry, "minecraft:item"}
  @enchanted ["minecraft:enchantments", "minecraft:stored_enchantments"]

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

  # `AnyValue` of a component of which nothing more is asked.
  defp predicate(name, tag) do
    case ItemPredicate.partial!({:compound, %{name => tag}}) do
      [{:has, _}] ->
        {:compound, _} = tag
        {:compound, %{}}

      _ ->
        tag
    end
  end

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
    lock |> ItemPredicate.read() |> ItemPredicate.passes?(stack)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp data({:compound, _} = tag), do: tag

  defp data({:string, text}) do
    {tag, _} = Snbt.parse(Reader.new(text))
    tag
  end
end
