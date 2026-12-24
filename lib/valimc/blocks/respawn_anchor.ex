defmodule Valimc.Blocks.RespawnAnchor do
  @moduledoc """
  What a respawn anchor does (VMC-034s, vanilla's `RespawnAnchorBlock`):
  glowstone charges one up to four times, a charged one sets the spawn where
  the dimension lets it and blows up where not, and each respawn costs a
  charge. `scripts/check_sleep.exs` checks it against vanilla.
  """
  alias Valimc.Data.{BlockFacts, Blocks}
  alias Valimc.Protocol.ItemTypes

  @full 4
  @states for(
            n <- 0..@full,
            do: Blocks.state("respawn_anchor", %{"charges" => Integer.to_string(n)})
          )
          |> List.to_tuple()
  @charges for(n <- 0..@full, into: %{}, do: {elem(@states, n), n})
  @fuel ItemTypes.id("glowstone")
  @sides [{0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}]

  @doc "The charges of block state `state`, or nil when it is no respawn anchor."
  def charges(state), do: @charges[state]

  @doc "`state` with a charge more (`charge`), or nil when it takes none."
  def charged(state) do
    with n when n != nil and n < @full <- @charges[state],
         do: elem(@states, n + 1),
         else: (_ -> nil)
  end

  @doc "`state` after somebody respawned at it."
  def spent(state), do: elem(@states, @charges[state] - 1)

  @doc "Whether `stack` charges an anchor (`isRespawnFuel`)."
  def fuel?(stack), do: stack != nil and stack.item_id == @fuel

  @doc """
  What the use of the anchor `state` with the `hand` that holds `held` does,
  the off hand holding `off` (`useItemOn`, then `useWithoutItem`):
  `{:charge, state}`, `:explode` where anchors do not work (`works`),
  `:spawn` to set the spawn, or `:pass`.
  """
  def use(state, hand, held, off, works) do
    charged = charged(state)

    cond do
      fuel?(held) and charged != nil -> {:charge, charged}
      # The off hand's glowstone charges it next.
      hand == :main and fuel?(off) and charged != nil -> :pass
      hand != :main or charges(state) == 0 -> :pass
      works -> :spawn
      true -> :explode
    end
  end

  @doc """
  The cells around the anchor at `{x, y, z}` that say whether it explodes in
  water: above it, its sides and what is below those (`explode`).
  """
  def around({x, y, z}) do
    sides = for {dx, 0, dz} <- @sides, do: {x + dx, y, z + dz}
    [{x, y + 1, z} | sides ++ for({a, b, c} <- sides, do: {a, b - 1, c})]
  end

  @doc """
  Whether an anchor explodes in water, whose blocks it then spares: `states`
  are those of `around/1`, nil for an unknown one.
  """
  def drowned?([above | states]) do
    {sides, below} = Enum.split(states, length(@sides))

    water?(above) or
      Enum.any?(Enum.zip(sides, below), fn {side, under} -> flows?(side, under) end)
  end

  # `isWaterThatWouldFlow`: a water source, or flowing water of at least two
  # with no water below it.
  defp flows?(state, below) do
    fluid = BlockFacts.fluid(state || 0)

    cond do
      fluid.kind != :water -> false
      fluid.source -> true
      fluid.amount < 2 -> false
      true -> not water?(below)
    end
  end

  defp water?(state), do: BlockFacts.fluid(state || 0).kind == :water
end
