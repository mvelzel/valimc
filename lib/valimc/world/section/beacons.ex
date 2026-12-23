defmodule Valimc.World.Section.Beacons do
  @moduledoc """
  This section's beacons (VMC-045b1, `Valimc.Blocks.Beacon`): every 80 game
  ticks each looks at its pyramid and its sky, tells the players around it when
  it starts or stops, and gives them its effects. What it holds is its
  preserved compound, written when its levels or its effects change.

  Vanilla follows the beam ten blocks a tick and uses what its last walk
  found; here the whole column is read when it matters.
  """
  alias Valimc.Blocks.{Beacon, BlockEntityTypes}
  alias Valimc.Data.{Box, Grid}
  alias Valimc.Player.Advancements
  alias Valimc.World.{BlockEntities, Blocks, Dimension, RegionGeneration, Sounds}
  alias Valimc.World.Section.{Mobs, Rules}

  @type_id BlockEntityTypes.type_named("minecraft:beacon")
  @states Beacon.states()
  @period Beacon.period()

  @doc "The beacons' tick at game tick `tick`, in the chunks that tick."
  def tick(state, tick) when rem(tick, @period) != 0, do: state

  def tick(state, _tick) do
    for chunk <- state.tickets.simulated,
        Grid.region_key(chunk) == state.key,
        not RegionGeneration.absent?(state.generation, chunk),
        {position, _} <- Blocks.find(state.blocks, chunk, @states),
        reduce: state do
      state -> work(state, position)
    end
  end

  defp work(state, position) do
    fields = fields(state, position)
    %{levels: before} = view = Beacon.view(fields)

    if lit?(state, position) do
      {min_y, height} = Dimension.bounds(state.dimension)

      levels =
        case Beacon.levels(position, min_y, &Mobs.local_or_sibling_block(state, &1)) do
          :unknown -> before
          levels -> levels
        end

      if levels > 0, do: give(state, position, %{view | levels: levels}, height)

      cond do
        before == 0 and levels > 0 ->
          sound(position, "activate")
          box = Beacon.seen_box(position)

          for %{box: player, uuid: uuid} <- state.player_bodies,
              Box.intersects?(box, player),
              do: Advancements.trigger(uuid, :construct_beacon, %{level: levels})

        before > 0 and levels == 0 ->
          sound(position, "deactivate")

        true ->
          :ok
      end

      if levels == before,
        do: state,
        else: write(state, position, Map.put(fields, "Levels", {:int, levels}))
    else
      state
    end
  end

  defp give(state, position, view, height) do
    sound(position, "ambient")
    actions = for {id, rung} <- Beacon.effects(view), do: {:add, id, [rung]}
    box = Beacon.reach(position, view.levels, height)

    if actions != [] do
      for %{box: player, uuid: uuid} <- state.player_bodies,
          Box.intersects?(box, player),
          do: send(self(), {:player, uuid, {:splash, actions, nil}})
    end
  end

  # Whether the beam of the beacon at `position` reaches the sky.
  defp lit?(state, {x, y, z}) do
    {min_y, height} = Dimension.bounds(state.dimension)
    top = min_y + height - 1

    y >= top or
      case Blocks.read_box(state.blocks, {x, y + 1, z}, {x, top, z}) do
        {:ok, states} -> Beacon.clear?(for <<state::16 <- states>>, do: state)
        _ -> false
      end
  end

  @doc """
  The effects a player chose in the menu (`BeaconMenu.updateEffects`), ids or
  nil: `{:ok, state}`, or an error where the levels do not allow them.
  """
  def choose(state, position, primary, secondary) do
    fields = fields(state, position)

    cond do
      not Beacon.beacon?(Blocks.get(state.blocks, position)) ->
        {:error, :missing}

      not Beacon.valid?(primary, secondary, Beacon.view(fields).levels) ->
        {:error, :invalid_effects}

      true ->
        if lit?(state, position), do: sound(position, "power_select")
        {:ok, write(state, position, Beacon.choose(fields, primary, secondary))}
    end
  end

  @doc "The beacons among `previous` that `edits` took away go out."
  def removed(edits, previous) do
    for {position, block} <- edits,
        Beacon.beacon?(previous[position]),
        not Beacon.beacon?(block),
        do: sound(position, "deactivate")

    :ok
  end

  # A beacon a player placed has no compound before its first levels.
  defp fields(state, position) do
    case BlockEntities.tag(state.block_entities, position, Blocks.get(state.blocks, position)) do
      {:compound, fields} -> fields
      nil -> %{}
    end
  end

  defp write(state, {x, _, z} = position, fields) do
    case BlockEntities.write(state.block_entities, position, @type_id, {:compound, fields}) do
      {:ok, entities} ->
        Rules.light_changed(%{state | block_entities: entities}, [Grid.chunk_key(x, z)])

      _ ->
        state
    end
  end

  defp sound(position, name),
    do: Sounds.play(position, "minecraft:block.beacon." <> name, :block)
end
