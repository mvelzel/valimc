defmodule Valimc.Protocol.Enchantments do
  @moduledoc "Bounded 26.3 enchantment maps using the negotiated core-pack holder IDs."
  alias Valimc.Protocol.Wire
  alias Valimc.Data.{Registries, Tags}
  @registry "minecraft:enchantment"
  @max_entries 1024

  def names, do: Registries.names(Tags.current(), @registry)
  def id(name), do: Registries.id(@registry, name)
  def name(id), do: Registries.name(@registry, id)
  def max_entries, do: @max_entries

  def valid?(values) when is_map(values) and map_size(values) <= @max_entries,
    do:
      Enum.all?(values, fn {name, level} ->
        id(name) != nil and is_integer(level) and level in 0..255
      end)

  def valid?(_), do: false

  def take(bytes) do
    {count, rest} = Wire.take_varint(bytes)
    require!(count in 0..@max_entries, :enchantment_count_limit)
    {values, rest} = read(rest, count, %{})
    # Mojang validates final values after map decoding; overwritten levels do not survive.
    require!(valid?(values), :invalid_enchantment_level)
    {values, rest}
  end

  def encode(values) do
    require!(valid?(values), :invalid_enchantments)
    ordered = values |> Enum.map(fn {name, level} -> {id(name), level} end) |> Enum.sort()

    [
      Wire.varint(map_size(values)),
      Enum.map(ordered, fn {id, level} -> [Wire.varint(id), Wire.varint(level)] end)
    ]
  end

  defp read(bytes, 0, values), do: {values, bytes}

  defp read(bytes, count, values) do
    {id, rest} = Wire.take_varint(bytes)
    name = name(id)
    require!(name != nil, :unknown_enchantment)
    {level, rest} = Wire.take_varint(rest)
    read(rest, count - 1, Map.put(values, name, level))
  end

  defp require!(true, _), do: :ok
  defp require!(false, reason), do: throw({:enchantment_error, reason})
end
