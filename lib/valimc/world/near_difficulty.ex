defmodule Valimc.World.NearDifficulty do
  @moduledoc """
  The difficulty at a place (`ServerLevel.getCurrentDifficultyAt`,
  VMC-097j): the world's, harder as the world ages, as players stay in the
  chunk and by the moon there. Mobs read theirs in Rust
  (`mobs::ai::spawn::local`); this is for what their owners decide.
  """
  alias Valimc.Data.Grid
  alias Valimc.Living.LocalDifficulty
  alias Valimc.World.{Attributes, Blocks, Clock}

  @doc "The `LocalDifficulty` at `{x, y, z}` in `dimension` over the section store `blocks` (nil: not here)."
  def at(dimension, blocks, {x, _, z} = position) do
    {difficulty, _} = Clock.difficulty()
    level = elem({:peaceful, :easy, :normal, :hard}, difficulty.level)
    chunk = Grid.chunk_key(floor(x), floor(z))
    inhabited = if blocks, do: Map.get(Blocks.inhabited(blocks), chunk, 0), else: 0
    phase = Attributes.at(dimension, "minecraft:visual/moon_phase", position)

    LocalDifficulty.new(
      level,
      Clock.day_ticks(),
      inhabited,
      LocalDifficulty.moon_brightness(phase)
    )
  end

  @doc "`at/3` in section `state` or one of its group's."
  def in_section(state, {x, _, z} = position) do
    key = Grid.region_key(Grid.chunk_key(floor(x), floor(z)))
    blocks = if key == state.key, do: state.blocks, else: state.siblings[key][:blocks]
    at(state.dimension, blocks, position)
  end
end
