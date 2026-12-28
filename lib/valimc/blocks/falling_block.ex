defmodule Valimc.Blocks.FallingBlock do
  @moduledoc """
  Blocks that fall (VMC-050a2): sand, red sand and gravel
  (`ColoredFallingBlock`), concrete powder, anvils and the dragon egg, as
  vanilla's `FallingBlock` and `FallingBlockEntity` decide.

  - **Fall.** Placed or disturbed, the block checks two ticks later (the
    block rules schedule it, `FallingBlock.onPlace`/`updateShape`); with a
    free cell below (`free?/1`) and inside the world it becomes a falling
    block (`{:fall, position, state}`), leaving its fluid behind. The tick
    effect is the owner's to apply.
  - **Landing.** `landing/4` is what a falling block on the ground (or
    concrete powder in water) does at its cell: it places its block where
    the cell can be replaced, it would not fall on and it survives there,
    concrete powder hardening when the replaced cell or a side holds water
    (`ConcretePowderBlock.onLand`) and what can hold water taking a source
    it lands in; otherwise it drops as an item. Stalactites, scaffolding and
    suspicious sand and gravel begin to fall in the block rules (VMC-031d)
    and land here as the others do.
  """
  use Valimc.Blocks.Behaviour
  use Valimc.Data.Tags
  alias Valimc.Data.{BlockFacts, Blocks}

  @powder "ConcretePowderBlock"
  @speleothems ["PointedDripstoneBlock", "SulfurSpikeBlock", "IcicleBlock"]

  @doc "Whether `state` is a speleothem's, whose tip hurts what it falls on."
  def speleothem?(state), do: Blocks.class(state) in @speleothems

  # `read` answers nil outside the region and the build height, so a block
  # on the world's floor stays (`pos.getY() >= level.getMinY()`).
  @impl true
  def scheduled_tick({x, y, z} = position, state, read, _random) do
    case read.({x, y - 1, z}) do
      nil -> []
      below -> if free?(below), do: [{:fall, position, state}], else: []
    end
  end

  tagged(fire(tags), do: Map.from_keys(ids(tags, "block", "fire"), true))

  @doc """
  `FallingBlock.isFree`: air, fire, a liquid or a replaceable state; a
  falling block falls into it and does not land on it.
  """
  def free?(state),
    do:
      BlockFacts.air?(state) or BlockFacts.flag?(state, :replaceable) or
        BlockFacts.flag?(state, :liquid) or is_map_key(fire(), Blocks.block_id(state))

  @doc "Whether `state` is concrete powder."
  def powder?(state), do: Blocks.class(state) == @powder

  @doc "Whether `state` holds water (`FluidState.is(FluidTags.WATER)`)."
  def water?(state), do: BlockFacts.fluid(state).kind == :water

  @doc """
  What a falling block of `block` does on landing in `cell` (its state
  there), with `below` the cell under it and `sides` the states of the cells
  above and beside it, each with whether its face toward the cell is sturdy
  (for concrete powder's water, and what holds the block): `{:place, state}`
  or `:drop`.
  """
  def landing(block, cell, below, sides) do
    stuck = powder?(block) and water?(cell)
    falls_on = free?(below) and not stuck

    if BlockFacts.flag?(cell, :replaceable) and not falls_on and survives?(block, below, sides) do
      {:place, landed(block, cell, sides)}
    else
      :drop
    end
  end

  # `canSurvive` of what falls: a stalactite hangs from a sturdy face or
  # another stalactite of its block; scaffolding stands within six blocks of
  # its support; the others stand anywhere.
  defp survives?(block, below, [{above, sturdy} | beside]) do
    id = Blocks.block_id(block)

    case Blocks.class(block) do
      class when class in @speleothems ->
        sturdy or
          (Blocks.block_id(above) == id and property(above, "vertical_direction") == "down")

      "ScaffoldingBlock" ->
        cond do
          Blocks.block_id(below) == id -> property(below, "distance") != "7"
          BlockFacts.flag?(below, :sturdy_up) -> true
          true -> Enum.any?(beside, fn {s, _} -> near_support?(s, id) end)
        end

      _ ->
        true
    end
  end

  defp survives?(_block, _below, []), do: true

  defp near_support?(state, id),
    do: Blocks.block_id(state) == id and property(state, "distance") not in ["6", "7"]

  defp property(state, name), do: Map.new(Blocks.properties(state))[name]

  # `ConcretePowderBlock.onLand`: concrete where the replaced cell holds
  # water or a side's water touches it (`touchesLiquid`).
  defp landed(block, cell, sides) do
    if powder?(block) and (water?(cell) or Enum.any?(sides, &touches?/1)),
      do: concrete(block),
      else: waterlogged(block, cell)
  end

  # What can hold water holds the source it lands in.
  defp waterlogged(block, cell) do
    case {Map.new(Blocks.properties(block)), BlockFacts.fluid(cell)} do
      {%{"waterlogged" => _} = properties, %{kind: :water, source: true}} ->
        Blocks.state(
          Blocks.name(Blocks.block_id(block)),
          Map.put(properties, "waterlogged", "true")
        )

      _ ->
        block
    end
  end

  defp touches?({state, sturdy_toward}), do: water?(state) and not sturdy_toward

  defp concrete(block) do
    name = Blocks.name(Blocks.block_id(block))
    Blocks.default_state(String.replace_suffix(name, "_powder", ""))
  end

  @doc "The state a block falls as: unwaterlogged (`FallingBlockEntity.fall`)."
  def falling_state(state) do
    case Blocks.properties(state) do
      %{"waterlogged" => "true"} ->
        Blocks.state(Blocks.name(Blocks.block_id(state)), %{"waterlogged" => "false"})

      _ ->
        state
    end
  end
end
