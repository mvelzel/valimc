defmodule Valimc.Data.BlockStateTag do
  @moduledoc """
  A block state as NBT (`BlockState.CODEC`, VMC-053q1): the block's id where
  it is its default state, else `{id, properties}`.
  """
  alias Valimc.Data.Blocks

  @doc "The tag of `state`."
  def write(state) do
    name = Blocks.name(Blocks.block_id(state))
    id = {:string, "minecraft:" <> name}

    if state == Blocks.default_state(name) do
      id
    else
      properties = for {key, value} <- Blocks.properties(state), do: {key, {:string, value}}
      {:compound, %{"id" => id, "properties" => {:compound, Map.new(properties)}}}
    end
  end

  @doc "`{:ok, state}` of a tag, or `:error`."
  def read({:string, id}), do: read({:compound, %{"id" => {:string, id}}})

  def read({:compound, %{"id" => {:string, id}} = fields}) do
    name = String.replace_prefix(id, "minecraft:", "")

    if Blocks.id(name) do
      {:ok, state(name, fields["properties"])}
    else
      :error
    end
  end

  def read(_tag), do: :error

  # A property or value the block has not leaves its default, as the lenient codec.
  defp state(name, {:compound, given}) do
    known =
      Map.new(Blocks.definitions(name), fn {key, values} -> {key, Tuple.to_list(values)} end)

    given = for {key, {:string, value}} <- given, into: %{}, do: {key, value}

    if Enum.all?(given, fn {key, value} -> value in Map.get(known, key, []) end),
      do: Blocks.state(name, given),
      else: Blocks.default_state(name)
  end

  defp state(name, _none), do: Blocks.default_state(name)
end
