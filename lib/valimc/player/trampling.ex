defmodule Valimc.Player.Trampling do
  @moduledoc """
  A player's landing that tramples farmland (VMC-039a, `FarmlandBlock.fallOn`
  with `Valimc.Blocks.Farmland.tramples?/4`, but where the spawn is protected
  from the player): the farmland's owner turns it to dirt,
  then a player standing in the dirt's top sixteenth goes up onto it
  (`Block.pushEntitiesUp`, a teleport that keeps its motion). Turtle eggs a
  player lands or stands on may lose one (VMC-043e, `TurtleEggBlock`), and
  redstone ore it stands on lights up (VMC-005e, `RedStoneOreBlock.stepOn`).
  Brittle ice cracks under it, sneaking or not (`BrittleIceBlock.stepOn`).
  """
  alias Valimc.Admin.Protection
  alias Valimc.Blocks.Farmland
  alias Valimc.Data.Grid
  alias Valimc.World.Region

  @brittle_ice MapSet.new(Valimc.Data.Blocks.states("brittle_ice"))
  @turtle_eggs MapSet.new(Valimc.Data.Blocks.states("turtle_egg"))

  @doc "After a move, judged by `view`, that landed on `{state, distance, cell}` (or nil)."
  def land(state, nil, view), do: step_on(state, view)

  # `TurtleEggBlock.fallOn`: one chance in three it loses an egg (VMC-043e).
  def land(%{life_stage: :alive} = state, {block, distance, {x, y, z} = cell}, view) do
    if MapSet.member?(@turtle_eggs, block), do: crush(state, cell, 3)
    state = step_on(state, view)
    {:ok, size} = Valimc.Living.PlayerBody.dimensions(state.player)

    with true <- Farmland.tramples?(block, distance, {size["width"], size["height"]}, roll()),
         false <- Protection.protected?(state.player.uuid, cell),
         {:ok, owner} <-
           Valimc.World.existing_owner(Grid.section(state.player.dimension, Grid.chunk_key(x, z))),
         {:ok, 1} <- Region.bucket(owner, {:trample, cell}) do
      push_up(state, y + 1.0)
    else
      _ -> state
    end
  end

  def land(state, _landed, _view), do: state

  # `TurtleEggBlock.stepOn` on the ground, not sneaking: one chance in a
  # hundred the eggs it stands on lose one (VMC-043e).
  defp step_on(%{life_stage: :alive, player: player} = state, view) do
    {x, y, z} = {player.x, player.y, player.z}
    cell = {floor(x), floor(y - 0.2), floor(z)}

    with true <- player.motion.on_ground,
         block when block != nil <-
           Valimc.World.View.block(view, cell) do
      careful =
        Valimc.Player.Input.pressed?(Map.get(player, :input, %Valimc.Player.Input{}), :shift)

      cond do
        MapSet.member?(@brittle_ice, block) -> crack(state, cell)
        careful -> :ok
        MapSet.member?(@turtle_eggs, block) -> crush(state, cell, 100)
        Valimc.Blocks.RedstoneOre.lights(block) != nil -> light(state, cell)
        true -> :ok
      end
    end

    state
  end

  defp step_on(state, _view), do: state

  defp crack(state, cell) do
    if not Protection.protected?(state.player.uuid, cell) and
         not Valimc.Data.EntityTypes.tag?("minecraft:player", "does_not_break_brittle_ice"),
       do: light(state, cell)
  end

  defp light(state, {x, _, z} = cell) do
    with {:ok, owner} <-
           Valimc.World.existing_owner(Grid.section(state.player.dimension, Grid.chunk_key(x, z))),
         do: Region.touch_block(owner, cell, :step, state.player.uuid)
  end

  defp crush(state, {x, _, z} = cell, odds) do
    with false <- Protection.protected?(state.player.uuid, cell),
         {:ok, owner} <-
           Valimc.World.existing_owner(Grid.section(state.player.dimension, Grid.chunk_key(x, z))),
         do: Region.crush_egg(owner, cell, odds)
  end

  @doc """
  Snow grew in `slabs` (`{box, top}`, VMC-039d): a player whose box one meets
  stands on it. A rider stays in its seat.
  """
  def raise(%{player: %{vehicle: %{}}} = state, _slabs), do: state

  def raise(%{phase: :play, life_stage: :alive, player: player} = state, slabs) do
    with false <- player.game_mode.current == :spectator,
         {:ok, %{box: box}} <-
           Valimc.Living.PlayerBody.geometry(player),
         {_, top} <-
           Enum.find(slabs, fn {slab, _} -> Valimc.Data.Box.intersects?(box, slab) end) do
      push_up(state, top)
    else
      _ -> state
    end
  end

  def raise(state, _slabs), do: state

  defp push_up(%{player: player} = state, top) do
    if player.y < top and player.y > top - 1.0,
      do: Valimc.Player.Movement.relocate(state, %{player | y: top}, false),
      else: state
  end

  defp roll, do: (:rand.uniform(16_777_216) - 1) / 16_777_216
end
