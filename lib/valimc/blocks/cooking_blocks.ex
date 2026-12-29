defmodule Valimc.Blocks.CookingBlocks do
  @moduledoc "The furnaces' kinds and the light states that keep their facing."
  alias Valimc.Data.Blocks

  @kinds [:furnace, :smoker, :blast_furnace]
  @cells for kind <- @kinds,
             facing <- ~w(north south west east),
             do:
               {kind,
                Map.new([true, false], fn lit ->
                  {lit, Blocks.state("#{kind}", %{"facing" => facing, "lit" => "#{lit}"})}
                end)}
  @states for {kind, pair} <- @cells, {_, state} <- pair, into: %{}, do: {state, kind}
  @lit for {_, pair} <- @cells, {_, state} <- pair, into: %{}, do: {state, pair}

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

  @doc "A furnace of `kind` as it is placed without a player."
  def default_state(kind) when kind in @kinds, do: Blocks.default_state("#{kind}")
end
