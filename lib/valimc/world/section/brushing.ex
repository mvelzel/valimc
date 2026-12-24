defmodule Valimc.World.Section.Brushing do
  @moduledoc """
  A section's suspicious blocks under a brush (VMC-034t,
  `BrushableBlockEntity`): `Valimc.Blocks.Brushable` says how far each is, here
  the block shows it, its loot table gives what it hides at the first brush,
  and the last one drops that and leaves the plain block.

  What it hides stays in its block entity, saved; the side brushed is only in
  what clients hear (`update`), which shows the item coming out there.
  """
  import Valimc.World.Section
  alias Valimc.Blocks.{Brushable, Loot}
  alias Valimc.Data.Grid
  alias Valimc.Entity.ItemMotionState
  alias Valimc.Protocol.{ItemData, ItemStack}
  alias Valimc.World.{BlockEntities, Blocks, Tickets}
  alias Valimc.World.Section.Rules

  # `LevelEvent.PARTICLES_AND_SOUND_BRUSH_BLOCK_COMPLETE`.
  @complete 3008

  @doc """
  A brush from side `face` of the block at `position` by a player with `luck`:
  `{{:ok, %{done, table}}, state}`, or `{{:error, reason}, state}`.
  """
  def brush(state, position, face, luck) do
    block = Blocks.get(state.blocks, position)

    if Brushable.brushable?(block) do
      now = state.game_tick

      case Brushable.brush(state.brushing[position] || %Brushable{}, now, face) do
        {:waits, dig} ->
          {{:ok, %{done: false, table: nil}}, put_in(state.brushing[position], dig)}

        {step, dig} ->
          {state, table} = unpack(state, position, block, luck)

          {done, state} =
            if step == :done,
              do: finish(state, position, block, dig),
              else: {false, show(state, position, block, dig)}

          {{:ok, %{done: done, table: table}}, state}
      end
    else
      {{:error, :missing}, state}
    end
  end

  @doc "The blocks brushed before look at themselves at game tick `tick`, where chunks tick."
  def tick(state, tick) do
    for {{x, _, z} = position, %{look: look} = dig} <- state.brushing,
        look <= tick,
        Tickets.simulated?(state.tickets, Grid.chunk_key(x, z)),
        reduce: state do
      state ->
        block = Blocks.get(state.blocks, position)

        # Another block there, or one put anew, was never brushed.
        if Brushable.brushable?(block) and block == Brushable.dusted(block, dig),
          do: show(state, position, block, Brushable.check(dig, tick)),
          else: %{state | brushing: Map.delete(state.brushing, position)}
    end
  end

  # The block at `position` as dusted as `dig` has it, nil for a covered one.
  defp show(state, position, block, dig) do
    brushing =
      if dig,
        do: Map.put(state.brushing, position, dig),
        else: Map.delete(state.brushing, position)

    state = side(%{state | brushing: brushing}, position, block, dig && dig.face)

    case Brushable.dusted(block, dig) do
      ^block ->
        state

      dusted ->
        {_, state} = edit(state, position, block, dusted)
        Rules.publish_block_entity(state, position)
        state
    end
  end

  # `brushingCompleted`: whether it is brushed out, which the next brush tries
  # again where the section takes no edit now.
  defp finish(state, position, block, dig) do
    held = held(state, position, block)

    case edit(state, position, block, Brushable.into(block)) do
      {true, state} ->
        publish_level_events(state, [{position, @complete, block}])
        state = %{state | brushing: Map.delete(state.brushing, position)}
        {true, drop(state, position, dig.face, held)}

      {false, state} ->
        {false, state}
    end
  end

  defp edit(state, position, from, to) do
    action = {:edit, position, from, to, nil, [:updates]}

    case Rules.rule_run(state, %{actions: [action]}) do
      {state, %{results: [n]}} when n > 0 -> {true, state}
      {state, _} -> {false, state}
    end
  end

  defp drop(state, _position, _face, nil), do: state

  defp drop(state, position, face, stack) do
    {x, y, z} = Brushable.out(position, face)

    create_group_body(state, %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x,
      y: y,
      z: z,
      stack: Brushable.split(stack, 9 + :rand.uniform(21)),
      motion: %ItemMotionState{velocity: {0.0, 0.0, 0.0}}
    })
  end

  defp held(state, position, block) do
    with {:compound, %{"item" => item}} <-
           BlockEntities.tag(state.block_entities, position, block),
         {:ok, %ItemStack{} = stack} <- ItemData.stack(item) do
      stack
    else
      _ -> nil
    end
  end

  # `unpackLootTable`: `{state, table}`, the table nil when it was open already.
  defp unpack(state, {x, y, z} = position, block, luck) do
    with {:compound, %{"LootTable" => {:string, table}} = fields} <-
           BlockEntities.tag(state.block_entities, position, block) do
      table = if String.contains?(table, ":"), do: table, else: "minecraft:" <> table
      seed = with({:long, seed} <- fields["LootTableSeed"], do: seed, else: (_ -> 0))

      item =
        case Loot.items(table, seed, {x, y, z}, luck: luck) do
          {:ok, [stack | _], _} -> %{"item" => ItemData.tag(stack)}
          _ -> %{}
        end

      kept = Map.merge(Map.drop(fields, ["LootTable", "LootTableSeed", "item"]), item)

      case BlockEntities.write(
             state.block_entities,
             position,
             Brushable.type_id(),
             {:compound, kept}
           ) do
        {:ok, entities} -> {%{state | block_entities: entities}, table}
        _ -> {state, nil}
      end
    else
      _ -> {state, nil}
    end
  end

  # The side being brushed in what clients hear of the block entity.
  defp side(state, position, block, face) do
    entities = state.block_entities

    # One a player or `/setblock` put has no compound yet.
    entities =
      if BlockEntities.live(entities, position, block) do
        entities
      else
        case BlockEntities.write(entities, position, Brushable.type_id(), {:compound, %{}}) do
          {:ok, entities} -> entities
          _ -> entities
        end
      end

    case BlockEntities.live(entities, position, block) do
      nil -> state
      _ -> %{state | block_entities: BlockEntities.show(entities, position, side_tag(face))}
    end
  end

  defp side_tag(nil), do: %{}
  defp side_tag(face), do: %{"hit_direction" => {:byte, face}}
end
