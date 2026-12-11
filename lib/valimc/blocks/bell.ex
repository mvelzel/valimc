defmodule Valimc.Blocks.Bell do
  @moduledoc """
  Bells as the region owner meets them (VMC-044e5, vanilla's `BellBlock`):
  which hits ring one (`isProperHit`) and the sound of its resonance. The
  Rust rules ring it (`ring_bell`: its block event and its sound, a rising
  redstone edge too); the owner keeps its block entity's state per section
  (`RegionData.bells`) and runs it over the group's mob world
  (`Native.mob_world_bell_ring/4`, `mob_world_bell_tick/3`).
  """
  alias Valimc.Data.{Blocks, Float32}

  @bell Blocks.id("bell")
  @faces ~w(down up north south west east)
  # `clickY > 0.8124F`: the float widened.
  @top Float32.round(0.8124)

  @doc "The bell's block id."
  def id, do: @bell

  @doc "Whether `state` is a bell."
  def bell?(state) when is_integer(state), do: Blocks.block_id(state) == @bell
  def bell?(_), do: false

  @doc """
  `BellBlock.isProperHit(state, face, y)`: a hit on face `face` (its 3D data
  value: down 0, up 1, north 2, south 3, west 4, east 5) at height `y` above
  the block's bottom rings the bell: never on the top or bottom face or
  above 0.8124; a floor bell on the faces of its facing's axis, a wall bell
  on the others, a ceiling bell on any side.
  """
  def proper_hit?(state, face, y) when face in 0..5 and is_number(y) do
    props = Map.new(Blocks.properties(state))
    facing = Enum.find_index(@faces, &(&1 == props["facing"]))
    axis = &div(&1, 2)

    cond do
      axis.(face) == 0 or y > @top -> false
      props["attachment"] == "floor" -> axis.(facing) == axis.(face)
      props["attachment"] == "ceiling" -> true
      true -> axis.(facing) != axis.(face)
    end
  end

  def proper_hit?(_state, _face, _y), do: false

  @doc "The bell's facing as a 3D data value (`attemptToRing` with no face, VMC-044e6)."
  def facing(state) do
    props = Map.new(Blocks.properties(state))
    Enum.find_index(@faces, &(&1 == props["facing"]))
  end

  @doc """
  Whether a hit at point `at` on face `face` of the block `state` in `cell`
  rings it: a bell hit properly at the point's height above the cell's
  bottom (`BellBlock.onHit`, a projectile's or a player's).
  """
  def rings?(state, face, {_, y, _} = _at, {_, cell_y, _} = _cell),
    do: bell?(state) and proper_hit?(state, face, y - cell_y)
end
