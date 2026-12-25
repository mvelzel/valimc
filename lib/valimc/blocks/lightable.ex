defmodule Valimc.Blocks.Lightable do
  @moduledoc """
  Campfires, candles and candle cakes: blocks fire lights and water or a hand
  puts out (VMC-032c6d, VMC-031c). One out of water that is not lit takes
  flint and steel, a fire charge or a burning projectile
  (`CampfireBlock`, `CandleBlock` and `CandleCakeBlock.canLight`).
  """
  use Valimc.Data.Tags
  alias Valimc.Data.Blocks

  # `{lit, what fire does to it, the other state}` of each state with `lit` in
  # the tags: a candle or a campfire takes no fire in water, nor without the
  # property that says so.
  tagged(toggled(tags),
    do:
      Map.new(
        for {tag, dry?} <- [{"candle_cakes", false}, {"candles", true}, {"campfires", true}],
            state <- block_states(tags, tag),
            properties = Map.new(Blocks.properties(state)),
            is_map_key(properties, "lit") do
          # Not a clause above, where a false one would leave the state out.
          lit = properties["lit"] == "true"
          name = Blocks.name(Blocks.block_id(state))
          other = Blocks.state(name, Map.put(properties, "lit", to_string(not lit)))
          {state, {lit, not lit and (not dry? or properties["waterlogged"] == "false"), other}}
        end
      )
  )

  tagged(candles(tags),
    do: MapSet.new(block_states(tags, "candles") ++ block_states(tags, "candle_cakes"))
  )

  @doc "Whether fire lights the block (`canLight`)."
  def can_light?(state), do: match?({_, true, _}, toggled()[state])

  @doc "Whether it burns."
  def lit?(state), do: match?({true, _, _}, toggled()[state])

  @doc "The state with `lit` set; a block that has none stays as it is."
  def with_lit(state, lit) when is_boolean(lit) do
    case toggled() do
      %{^state => {^lit, _, _}} -> state
      %{^state => {_, _, other}} -> other
      _ -> state
    end
  end

  @doc "Whether it is tagged as a candle or a candle cake (`AbstractCandleBlock.isLit`)."
  def candle?(state), do: MapSet.member?(candles(), state)

  @doc """
  Whether an empty hand's click at height `y` within the block puts it out:
  a lit candle anywhere, a candle cake only on its candle.
  """
  def pinched?(state, y) do
    case Blocks.class(state) do
      "CandleBlock" -> lit?(state)
      "CandleCakeBlock" -> lit?(state) and y > 0.5
      _ -> false
    end
  end
end
