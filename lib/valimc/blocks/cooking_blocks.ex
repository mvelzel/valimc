defmodule Valimc.Blocks.CookingBlocks do
  @moduledoc "The furnaces' kinds, light states that keep their facing, and placement by yaw."
  alias Valimc.Blocks.ChestPlacement
  alias Valimc.Data.Blocks

  @headings %{2 => "north", 3 => "south", 4 => "west", 5 => "east"}
  @kinds [:furnace, :smoker, :blast_furnace]
  @cells for kind <- @kinds,
             {heading, facing} <- @headings,
             do:
               {kind, heading,
                Map.new([true, false], fn lit ->
                  {lit, Blocks.state("#{kind}", %{"facing" => facing, "lit" => "#{lit}"})}
                end)}
  @states for {kind, _, pair} <- @cells, {_, state} <- pair, into: %{}, do: {state, kind}
  @lit for {_, _, pair} <- @cells, {_, state} <- pair, into: %{}, do: {state, pair}
  @placements Map.new(@cells, fn {kind, heading, pair} -> {{kind, heading}, pair[false]} end)

  @doc "Every state of a furnace, with its kind."
  def states, do: @states

  def kind(state), do: Map.get(@states, state)

  def lit(state, value) when is_boolean(value) do
    case @lit do
      %{^state => %{^value => result}} -> {:ok, result}
      _ -> {:error, :invalid_cooking_state}
    end
  end

  def lit(_, _), do: {:error, :invalid_cooking_state}

  def placement(kind, yaw) when kind in @kinds do
    case ChestPlacement.horizontal(yaw) do
      {:ok, heading} -> {:ok, Map.fetch!(@placements, {kind, heading})}
      _ -> {:error, :invalid_cooking_yaw}
    end
  end

  def placement(_, _), do: {:error, :invalid_cooking_kind}
end
