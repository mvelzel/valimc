defmodule Valimc.World.Loose do
  @moduledoc """
  What the tick of a body without a will shows around it (VMC-097k): an item,
  an orb, a primed TNT, a falling block or a minecart that touched water, slid
  down honey, bounced or was in the open top of a bubble column. `met` is what
  the kernel says of it (`valimc_core::physics::loose::Met`).
  """
  alias Valimc.Data.{Blocks, Float32}
  alias Valimc.Protocol.Particles

  @mushrooms MapSet.new(Blocks.states("shelf_mushroom"))

  @doc """
  The effects (`Section.Shots.projectile_effect/3`'s) of `met` at `position`,
  its sounds in the category `source`. An item and a TNT bounce on a shelf
  mushroom without a sound (`ShelfMushroomBlock.bounceOn`): `quiet`.
  """
  def effects(met, position, source, quiet \\ false)
  def effects(nil, _position, _source, _quiet), do: []

  def effects(met, position, source, quiet) do
    splash(met[:splash], position, source) ++
      slide(met.slid, position, source) ++
      bounce(met[:bounced], position, quiet) ++
      Enum.flat_map(Map.get(met, :bubbles, []), &bubbles/1)
  end

  # `Entity.doWaterSplashEffect` of an entity nobody controls. Its game event
  # comes from what a listener hears of moving bodies (`Footsteps`).
  defp splash(nil, _position, _source), do: []

  defp splash({x, y, z}, position, source) do
    flat = Float32.round(0.2)
    volume = min(1.0, Float32.round(:math.sqrt(x * x * flat + y * y + z * z * flat)) * flat)
    pitch = 1.0 + (:rand.uniform() - :rand.uniform()) * 0.4
    [{:sound, "minecraft:entity.generic.splash", source, position, volume, pitch}]
  end

  # `HoneyBlock.maybeDoSlideEffects`.
  defp slide(false, _position, _source), do: []

  defp slide(true, position, source) do
    sound = {:sound, "minecraft:block.honey_block.slide", source, position, 1.0, 1.0}

    if(:rand.uniform(5) == 1, do: [sound], else: []) ++
      if :rand.uniform(5) == 1, do: [{:event, 53, position}], else: []
  end

  # `Entity.restituteMovementAfterCollisions` and `ShelfMushroomBlock.bounceOn`.
  defp bounce(nil, _position, _quiet), do: []

  defp bounce(bounced, position, quiet) do
    sound = if not quiet, do: chime(bounced)
    List.wrap(sound) ++ [{:bounced, position}]
  end

  @doc "The sound of a bounce on `{cell, state}`, nil but for a shelf mushroom's."
  def chime({{x, y, z}, state}) do
    at = {x + 0.5, y + 0.5, z + 0.5}

    if MapSet.member?(@mushrooms, state),
      do: {:sound, "minecraft:block.shelf_mushroom.bounce", "block", at, 1.0, 1.0}
  end

  @doc "The splash over the open top of the bubble column at `cell`."
  def bubbles(cell) do
    for {name, at, spread, speed} <- Particles.bubbles(cell),
        do: {:particles, name, at, spread, speed, 1}
  end
end
