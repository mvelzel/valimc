defmodule Valimc.Blocks.Lightable do
  @moduledoc """
  Campfires, candles and candle cakes: blocks fire lights and water or a hand
  puts out (VMC-032c6d, VMC-031c). One out of water that is not lit takes
  flint and steel, a fire charge or a burning projectile
  (`CampfireBlock`, `CandleBlock` and `CandleCakeBlock.canLight`).
  """
  alias Valimc.Data.Blocks

  @tags Valimc.Protocol.Data.tags()["minecraft:block"]
  states = fn tag ->
    Enum.flat_map(@tags["minecraft:" <> tag], &Enum.to_list(Blocks.states(Blocks.name(&1))))
  end

  @candles MapSet.new(states.("candles") ++ states.("candle_cakes"))
  @states states.("campfires") ++ MapSet.to_list(@candles)
  @toggled (for state <- @states,
                properties = Map.new(Blocks.properties(state)),
                name = Blocks.name(Blocks.block_id(state)),
                into: %{} do
              # Not a clause above, where a false one would leave the state out.
              lit = properties["lit"] == "true"
              other = Blocks.state(name, Map.put(properties, "lit", to_string(not lit)))
              {state, {lit, properties["waterlogged"] == "true", other}}
            end)

  @doc "Whether fire lights the block (`canLight`)."
  def can_light?(state), do: match?({false, false, _}, @toggled[state])

  @doc "Whether it burns."
  def lit?(state), do: match?({true, _, _}, @toggled[state])

  @doc "The state with `lit` set; a block that has none stays as it is."
  def with_lit(state, lit) when is_boolean(lit) do
    case @toggled do
      %{^state => {^lit, _, _}} -> state
      %{^state => {_, _, other}} -> other
      _ -> state
    end
  end

  @doc "Whether it is a candle or a candle cake (`AbstractCandleBlock`)."
  def candle?(state), do: MapSet.member?(@candles, state)

  @doc """
  Whether an empty hand's click at height `y` within the block puts it out:
  a lit candle anywhere, a candle cake only on its candle.
  """
  def pinched?(state, y),
    do: candle?(state) and lit?(state) and (y > 0.5 or not cake?(state))

  @cakes MapSet.new(states.("candle_cakes"))
  defp cake?(state), do: MapSet.member?(@cakes, state)
end
