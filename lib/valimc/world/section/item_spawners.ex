defmodule Valimc.World.Section.ItemSpawners do
  @moduledoc """
  A section's ominous item spawners (VMC-034u): a tick of one, and what it lets
  go. An item a dispenser shoots is shot straight down from where it hangs, as
  the spawner's own; any other drops there.
  """
  import Valimc.World.Section
  alias Valimc.Blocks.Dispensing
  alias Valimc.Entity.{Body, OminousItemSpawner, Projectile, Store}
  alias Valimc.World.{GameEvents, Sounds, TickedBlocks}
  alias Valimc.World.Section.{Machines, Rules}

  @down {0, -1, 0}
  # A dispenser's own event, which only some items replace.
  @plain_shot 1002
  # A dispenser drops a trident, a spawner shoots it as it would an arrow.
  @trident Valimc.Protocol.ItemTypes.id("trident")
  @arrow %Valimc.Protocol.ItemStack{item_id: Valimc.Protocol.ItemTypes.id("arrow"), count: 1}

  @doc "The section after a tick of the spawner `entry`, its entity `id`."
  def tick(state, id, %{entity: e, body: %Body{} = body, revision: revision} = entry) do
    position = {e.x * 1.0, e.y * 1.0, e.z * 1.0}
    store = state.entities.store

    case OminousItemSpawner.tick(body.data) do
      {:gone, stack} ->
        {:ok, store} = Store.remove(store, store.epoch, id, revision)
        state = put_entities(state, store)
        if stack, do: let_go(state, entry, position, stack), else: state

      {data, told} ->
        if told == :warn,
          do:
            Sounds.play(
              cell(position),
              "minecraft:block.trial_spawner.about_to_spawn_item",
              :neutral
            )

        body = %{body | data: %{data | world_tick: state.game_tick}}

        case Store.step_body(store, state.key, id, revision, position, body) do
          {:ok, store, _} -> put_entities(state, store)
          _ -> state
        end
    end
  end

  defp let_go(state, %{entity: e}, position, stack) do
    owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: OminousItemSpawner.type()}
    {out, events} = released(stack, position, owner)
    GameEvents.emit(:entity_place, position)
    state |> let_out(out) |> Rules.release_effect({:level_events, events})
  end

  @doc """
  What leaves a spawner of `stack` at `position`, a record, and the level events
  that go with it. Any projectile is shot by its dispenser's power, also those a
  dispenser itself lets go another way (`spawnProjectile`).
  """
  def released(stack, {x, y, z} = position, owner) do
    at = cell(position)
    landed = {at, 3021, 1}

    case behaviour(stack) do
      {:projectile, config} ->
        body =
          stack
          |> shot(config)
          |> Projectile.shoot(@down, config.power, config.uncertainty)

        body = %{body | data: %{body.data | owner: owner}}
        record = Store.body_record(body, :crypto.strong_rand_bytes(16), position)

        {record,
         if(config.event == @plain_shot, do: [], else: [{at, config.event, 0}]) ++ [landed]}

      _ ->
        push = fn -> :rand.uniform() * 0.2 - 0.1 end
        {TickedBlocks.thrown(stack, {x, y, z}, {push.(), 0.2, push.()}), [landed]}
    end
  end

  defp behaviour(%{item_id: @trident}), do: Dispensing.behaviour(@arrow)
  defp behaviour(stack), do: Dispensing.behaviour(stack)

  defp shot(%{item_id: @trident} = stack, _config), do: Projectile.trident(nil, stack)
  defp shot(stack, config), do: Machines.projectile(stack, config)

  defp let_out(state, %{stack: _} = record), do: adopt_drops(state, [record])
  defp let_out(state, record), do: create_group_body(state, record)

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}
end
