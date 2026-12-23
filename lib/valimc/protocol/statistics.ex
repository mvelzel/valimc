defmodule Valimc.Protocol.Statistics do
  @moduledoc """
  Vanilla's statistics (VMC-052a), `minecraft:stat_type` and what each type
  counts: `mined` blocks, `crafted`, `used`, `broken`, `picked_up` and
  `dropped` items, `killed` and `killed_by` entity types, and the `custom`
  ones.

  A statistic is a custom one's name (`:bell_ring`) or a type and its value's
  registry id (`{:used, item}`). Its key, `{type id, value id}`, is what the
  counts, the packet and the files are made of.
  """
  import Valimc.Protocol.Wire, only: [varint: 1]
  alias Valimc.Data.{Blocks, BuiltinRegistries, EntityTypes}
  alias Valimc.Protocol.{ItemTypes, Packets, Registries}

  @stat_type "minecraft:stat_type"
  @custom_stat "minecraft:custom_stat"

  @types Map.new(
           ~w(mined crafted used broken picked_up dropped killed killed_by custom)a,
           &{&1, BuiltinRegistries.id(@stat_type, "minecraft:#{&1}")}
         )
  @names Map.new(@types, fn {type, id} -> {id, Atom.to_string(type)} end)
  @custom @types.custom
  @customs 0
           |> Stream.iterate(&(&1 + 1))
           |> Stream.map(&{&1, BuiltinRegistries.name(@custom_stat, &1)})
           |> Enum.take_while(&elem(&1, 1))
           |> Map.new(fn {id, "minecraft:" <> name} -> {String.to_atom(name), {@custom, id}} end)

  @type t :: atom | {atom, non_neg_integer}
  @type key :: {non_neg_integer, non_neg_integer}

  @doc "The key of a statistic; one that does not exist raises."
  def key(custom) when is_atom(custom), do: Map.fetch!(@customs, custom)
  def key({type, id}) when is_integer(id), do: {Map.fetch!(@types, type), id}

  @doc "The names of a key, `{\"used\", \"minecraft:stick\"}`, or nil when it names nothing."
  def names({type, id}) do
    with name when name != nil <- @names[type],
         value when value != nil <- value_name(name, id),
         do: {name, value}
  end

  @doc "The key of a type (without its namespace) and a value's full name, or nil."
  def named(type, value) do
    with id when id != nil <- value_id(type, value),
         {type, _} <- Enum.find(@names, &(elem(&1, 1) == type)),
         do: {type, id}
  end

  @doc "`ClientboundAwardStatsPacket`: the counts of `counts`, `[{key, count}]`."
  def packet(counts) do
    entries = for {{type, id}, count} <- counts, do: [varint(type), varint(id), varint(count)]
    Packets.packet("award_stats", [varint(length(counts)) | entries])
  end

  defp value_id("mined", "minecraft:" <> block), do: Blocks.id(block)

  defp value_id(type, value) when type in ~w(crafted used broken picked_up dropped),
    do: Registries.item_id(value)

  defp value_id(type, "minecraft:" <> _ = value) when type in ~w(killed killed_by),
    do: with(%{id: id} <- EntityTypes.fetch(value), do: id)

  defp value_id("custom", value), do: BuiltinRegistries.id(@custom_stat, value)
  defp value_id(_type, _value), do: nil

  defp value_name("mined", id),
    do: if(id in 0..(Blocks.block_count() - 1), do: "minecraft:" <> Blocks.name(id))

  defp value_name("custom", id), do: BuiltinRegistries.name(@custom_stat, id)

  defp value_name(type, id) when type in ~w(killed killed_by),
    do: if(id in 0..(MapSet.size(EntityTypes.names()) - 1), do: EntityTypes.name(id))

  defp value_name(_type, id), do: with(%{"name" => name} <- ItemTypes.item(id), do: name)
end
