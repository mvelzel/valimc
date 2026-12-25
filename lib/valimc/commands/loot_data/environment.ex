defmodule Valimc.Commands.LootData.Environment do
  @moduledoc """
  What loot data asks of the environment attributes where it is asked
  (`EnvironmentAttributeCheck`, `EnvironmentAttributeValue`, VMC-060b2).
  """
  import Valimc.Commands.LootData.Fields
  alias Valimc.Data.{EnvironmentAttributes, Float32, NBT}
  alias Valimc.Protocol.Data
  alias Valimc.World.{Clock, Dimension, View}

  @clock "minecraft:overworld"

  @doc "An attribute's name."
  def attribute!(tag) do
    name = id!(tag)
    if EnvironmentAttributes.fetch(name), do: name, else: refuse!("there is no attribute #{name}")
  end

  @doc "The name of one that is a number like `zero`."
  def number!(tag, zero) do
    name = attribute!(tag)

    if is_float(zero) and EnvironmentAttributes.number?(name),
      do: name,
      else: refuse!("#{name} is not such a number")
  end

  @doc "A value of the attribute `name`."
  def value!(name, tag) do
    %{"type" => type} = attribute = EnvironmentAttributes.fetch(name)
    value = EnvironmentAttributes.written(type, plain(type, tag))
    if value == nil, do: refuse!("it is no value of #{name}")
    with [least, most] <- attribute["range"], do: within!(value, least, most)
    value
  end

  @doc "The value of the attribute `name` where the context is, or its default where that is nowhere."
  def value(name, %{dimension: dimension} = context) do
    attribute = EnvironmentAttributes.fetch(name)
    origin = context[:origin]

    if attribute["positional"] and origin == nil do
      EnvironmentAttributes.written(attribute["type"], attribute["default"])
    else
      biome = origin && biome(dimension, origin)
      %{clocks: clocks, weather: %{rain_level: rain, thunder_level: thunder}} = Clock.snapshot()
      # `Level.getThunderLevel`: thunder is some of the rain.
      weather = {Float32.round(rain), Float32.round(thunder * rain)}
      time = clocks[@clock].total_ticks
      EnvironmentAttributes.value(name, Dimension.name(dimension), biome, time, weather)
    end
  end

  defp biome(dimension, origin) do
    with {:ok, id} <- View.stored_biome(View.new(dimension), origin),
         do: Data.registry_name("minecraft:worldgen/biome", id),
         else: (_ -> nil)
  end

  defp within!(value, least, most) do
    if (least && value < least) || (most && value > most), do: refuse!("it is out of range")
  end

  # A byte is a boolean only where one is asked for.
  defp plain("boolean", tag), do: flag!(tag)
  defp plain("tri_state", {:string, _} = tag), do: string!(tag)
  defp plain("tri_state", tag), do: flag!(tag)
  defp plain(_type, tag), do: term(tag)

  defp term({:compound, fields}), do: Map.new(fields, fn {key, tag} -> {key, term(tag)} end)
  defp term({:string, text}), do: text
  defp term({:list, _} = list), do: list |> NBT.items() |> Enum.map(&term/1)
  defp term({kind, _} = tag) when kind in [:float, :double], do: float!(tag)
  defp term(tag), do: int!(tag)
end
