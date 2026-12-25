defmodule Valimc.World.Lightning do
  @moduledoc """
  Where a thunderstorm strikes (VMC-039d, `ServerLevel.tickThunder` after its
  roll). The block rules roll for every chunk (`rules::live`'s thunder phase)
  and hand back each struck column with the level random's state; from there a
  task chooses the target, drawing on as vanilla does: the nearest lightning
  rod within 128 blocks that tops its column, else one of the living entities
  under open sky around the column, else the ground. Where it rains there a
  bolt falls (`Entity.LightningBolt`).

  One strike in a hundred or fewer, by the local difficulty, is a skeleton
  trap (`spawn_mobs`): its bolt only shows, and a skeleton horse is left
  there to wait for a player (VMC-046c4).
  """
  use Valimc.Data.Tags
  import Bitwise, only: [>>>: 2]
  alias Valimc.Data.{BlockFacts, Box, Grid, JavaRandom}
  alias Valimc.Entity.{Body, LightningBolt, Store}
  alias Valimc.Living.LocalDifficulty
  alias Valimc.World
  alias Valimc.World.{Climate, Dimension, GameRules, NearDifficulty, Pois, Region, View}

  @rod "minecraft:lightning_rod"
  tagged(rods(tags), do: MapSet.new(ids(tags, "block", "lightning_rods")))
  @reach 128
  # A player this near (blocks to the chunk's middle, across) lets it thunder.
  @near 128

  @doc """
  The struck columns of a tick's `strikes` (`BlockRules.run/4`) that a player
  is near enough to (`ChunkMap.anyPlayerCloseEnoughForSpawning`), each struck
  in a task; `living` are the group's living entities (`%{position, box}`),
  `stores` its sections' blocks by key, which know how long players stayed.
  """
  def strike(strikes, dimension, players, living, stores \\ %{})
  def strike([], _dimension, _players, _living, _stores), do: :ok

  def strike(strikes, dimension, players, living, stores) do
    for {{x, z}, random} <- strikes, near?({x >>> 4, z >>> 4}, players) do
      around = {x - 4.0, -1.0e9, z - 4.0, x + 5.0, 1.0e9, z + 5.0}

      near =
        for %{box: box, position: position} <- living,
            Box.intersects?(around, box),
            do: {position, box}

      start(dimension, fn -> land(dimension, {x, z}, random, near, stores) end)
    end

    :ok
  end

  defp near?({cx, cz}, players) do
    Enum.any?(players, fn {x, _, z} ->
      {dx, dz} = {cx * 16 + 8 - x, cz * 16 + 8 - z}
      dx * dx + dz * dz < @near * @near
    end)
  end

  defp start(dimension, fun) do
    Task.Supervisor.start_child(Valimc.TransferWorkers, fn -> Dimension.within(dimension, fun) end)
  catch
    :exit, _ -> :busy
  end

  defp land(dimension, column, random, living, stores) do
    view = View.new(dimension)

    with {:ok, level} <- level(view, column, living, stores) do
      case target(column, random, level) do
        {nil, _random} -> :dry
        {position, random} -> fall(dimension, position, trap?(position, random, level))
      end
    end
  end

  @doc """
  Make a bolt fall on the block at `{x, y, z}` (its bottom centre), one that
  only shows with a skeleton trap.
  """
  def fall(dimension, {x, y, z} = position, {trap?, _random}) do
    if trap?, do: trap(dimension, position)
    summon(dimension, {x + 0.5, y * 1.0, z + 0.5}, trap?)
  end

  # The skeleton horse of a trap, at the block's corner.
  defp trap(dimension, {x, y, z}) do
    {:ok, horse} = Body.new("minecraft:skeleton_horse")
    horse = %{horse | data: %{horse.data | trap: true}}
    position = {x * 1.0, y * 1.0, z * 1.0}
    record = Store.body_record(horse, :crypto.strong_rand_bytes(16), position)

    with {:ok, owner} <- World.owner(Grid.section(dimension, Grid.chunk_key(x, z))),
         do: Region.drop_items(owner, [record])
  end

  defp summon(dimension, {x, _, z} = position, visual) do
    with {:ok, owner} <- World.owner(Grid.section(dimension, Grid.chunk_key(x, z))),
         do: Region.drop_items(owner, [record(position, visual)])
  end

  @doc "The record of a new bolt at `position`, called by the player `cause`."
  def record(position, visual \\ false, cause \\ nil) do
    bolt = LightningBolt.new(visual, cause)
    Store.body_record(bolt, :crypto.strong_rand_bytes(16), position)
  end

  @doc """
  `findLightningTargetAround` and whether it rains there: `{position, random}`
  with the block the bolt falls on, or nil where it does not rain. `level`
  gives `bottom` (the lowest cell) and `top` (the highest), `ground` (the
  column's MOTION_BLOCKING height), `rods` (`(center) -> [position]`, in the
  order `PoiManager` finds them), `tops?` (whether a rod tops its column),
  `living` (`[{position, box}]`), `sees_sky?` and `rains?` of a cell.
  """
  def target({x, z}, random, level) do
    center = {x, level.ground, z}

    {position, random} =
      case center |> level.rods.() |> nearest(center) |> Enum.find(level.tops?) do
        {rx, ry, rz} ->
          {{rx, ry + 1, rz}, random}

        nil ->
          search =
            {x - 3.0, level.ground - 3.0, z - 3.0, x + 4.0, level.top + 5.0, z + 4.0}

          sighted =
            for {{ex, ey, ez}, box} <- level.living,
                Box.intersects?(search, box),
                cell = {floor(ex), floor(ey), floor(ez)},
                level.sees_sky?.(cell),
                do: cell

          cond do
            sighted != [] ->
              {n, random} = JavaRandom.next_int(random, length(sighted))
              {Enum.at(sighted, n), random}

            level.ground == level.bottom - 1 ->
              {{x, level.ground + 2, z}, random}

            true ->
              {center, random}
          end
      end

    {if(level.rains?.(position), do: position), random}
  end

  defp nearest(rods, {x, y, z}) do
    Enum.sort_by(rods, fn {rx, ry, rz} ->
      (rx - x) * (rx - x) + (ry - y) * (ry - y) + (rz - z) * (rz - z)
    end)
  end

  @doc """
  Whether a strike on `position` is a skeleton trap, and the random after it:
  drawn only while mobs spawn, never one on a lightning rod. `level` gives
  `spawn_mobs`, `difficulty` (a `LocalDifficulty`) and `rod?` of a cell.
  """
  def trap?({x, y, z}, random, level) do
    if level.spawn_mobs do
      {roll, random} = JavaRandom.next_double(random)
      chance = LocalDifficulty.effective(level.difficulty.({x, y, z})) * 0.01
      {roll < chance and not level.rod?.({x, y - 1, z}), random}
    else
      {false, random}
    end
  end

  @doc "Whether block state `state` is a lightning rod."
  def rod?(nil), do: false
  def rod?(state), do: MapSet.member?(rods(), Valimc.Data.Blocks.block_id(state))

  # The level around a struck column as its published chunks show it.
  defp level(view, {x, z}, living, stores) do
    {min_y, height} = Dimension.bounds(view.dimension)
    top = min_y + height - 1

    with {:ok, %{motion_blocking: ground}} <- View.column(view, x, z) do
      world = %{
        find: fn {x0, _, z0, _, _, _}, states ->
          View.find(view, Grid.chunk_key(x0, z0), MapSet.to_list(states))
        end
      }

      {:ok,
       %{
         bottom: min_y,
         top: top,
         ground: ground,
         living: living,
         rods: fn center ->
           for {_, rod} <- Pois.in_range(world, [@rod], center, @reach, :any), do: rod
         end,
         tops?: fn {rx, ry, rz} ->
           above = for y <- (ry + 1)..top//1, do: {rx, y, rz}
           Enum.all?(View.blocks(view, above), &(&1 != nil and BlockFacts.air?(&1)))
         end,
         sees_sky?: &sees_sky?(view, &1),
         rains?: &rains?(view, &1),
         rod?: &rod?(View.block(view, &1)),
         spawn_mobs: GameRules.get(:spawn_mobs),
         difficulty: fn {x, _, z} = position ->
           blocks = stores[Grid.region_key(Grid.chunk_key(x, z))]
           NearDifficulty.at(view.dimension, blocks, position)
         end
       }}
    end
  end

  @doc "Whether the cell at `position` sees the open sky (`canSeeSky`)."
  def sees_sky?(view, {x, y, z}) do
    match?({:ok, %{sky_source: sky}} when y >= sky, View.column(view, x, z))
  end

  @doc "`Level.isRainingAt`, the weather being wet."
  def rains?(view, {x, y, z} = position) do
    with {:ok, %{sky_source: sky, motion_blocking: ground}} when y >= sky and y >= ground <-
           View.column(view, x, z),
         {:ok, biome} <- View.biome(view, position) do
      Climate.precipitation(biome, position, Dimension.sea_level(view.dimension)) == :rain
    else
      _ -> false
    end
  end
end
