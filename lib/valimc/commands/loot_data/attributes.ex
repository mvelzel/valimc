defmodule Valimc.Commands.LootData.Attributes do
  @moduledoc """
  What loot conditions and numbers ask of environment attributes (VMC-053r8):
  `environment_attribute_check` and `environment_attribute`.
  """
  import Valimc.Commands.LootData.Fields
  alias Valimc.Data.{AttributeValues, Environment}
  alias Valimc.Protocol.RegistryFormats.Environment, as: Forms
  alias Valimc.Protocol.RegistryFormats.Reader
  alias Valimc.World.Attributes

  @doc "The name of an attribute there is."
  def name!(tag) do
    name = id!(tag)

    if Environment.attribute(name),
      do: name,
      else: refuse!("Unknown registry key in minecraft:environment_attribute: #{name}")
  end

  @doc "The name of one whose type is among `types`, for a number called `kind`."
  def number!(tag, types, kind) do
    name = name!(tag)

    if Environment.attribute(name)["type"] in types,
      do: name,
      else: refuse!("#{name} cannot be converted to #{kind}")
  end

  @doc "A value of the attribute `name`."
  def value!(name, tag) do
    case Forms.attribute_value(name, Reader.plain(tag)) do
      {:ok, value} -> AttributeValues.read(Environment.attribute(name)["type"], value)
      {:error, reason} -> refuse!(reason)
    end
  end

  @doc """
  What the attribute is in the context: at its place, and one that differs from place to place
  its own default without any.
  """
  def ask(name, context) do
    case {Environment.attribute(name)["positional"], context} do
      {true, %{origin: {_, _, _} = at, dimension: dimension}} when dimension != nil ->
        Attributes.at(dimension, name, at)

      {false, %{dimension: dimension}} when dimension != nil ->
        Attributes.value(dimension, name)

      _ ->
        name |> AttributeValues.start() |> elem(1)
    end
  end
end
