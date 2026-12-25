defmodule Valimc.Commands.LootData.Play do
  @moduledoc """
  A table of `Valimc.Commands.LootData` where the world asks for its drops
  (`Valimc.Blocks.Loot`): a chest that is opened, a mob that died, a block that broke.

  Asked in the process that owns the place, so that it knows what the caller says and what
  is published, and calls nobody: `Valimc.Commands.LootData.Context`'s `:known` entities.
  A structure an exploration map leads to is told in the call or asked for with
  `{:locate, tag, radius, skip_known}`, as Rust does.
  """
  alias Valimc.Commands.LootData
  alias Valimc.Commands.LootData.Tables
  alias Valimc.Data.JavaRandom
  alias Valimc.Player.PlayerList
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.Dimension

  @player "minecraft:player"

  @doc "What `Valimc.Blocks.Loot`'s function of that name gives for `table`."
  def run(table, {:fill, seed, position, opts}) do
    size = Keyword.get(opts, :size, 27)
    context = opts |> place() |> Map.put(:origin, middle(position))

    with {:ok, slots, _random} <-
           evaluate(seed, fn -> Tables.fill({:ref, :table, table}, size, context) end),
         do: {:ok, slots, opts[:next_map]}
  end

  def run(table, {:items, seed, position, opts}) do
    context = opts |> place() |> Map.put(:origin, middle(position))

    with {:ok, stacks, random} <- items(table, seed, context),
         do: {:ok, stacks, state(seed, random) || opts[:next_map]}
  end

  def run(table, {:entity, seed, position, death, opts}) do
    context = Map.merge(place(opts), dead(death, position))
    drawn(seed, items(table, seed, context))
  end

  def run(table, {:block, seed, {x, y, z} = position, break, opts}) do
    around =
      for {key, cell} <- [above: {x, y + 1, z}, below: {x, y - 1, z}],
          state = break[key],
          into: %{},
          do: {cell, state}

    context =
      Map.merge(place(opts), %{
        origin: middle(position),
        block_state: break.state,
        tool: break[:tool],
        radius: break[:radius],
        dynamic: dynamic(Map.get(break, :dynamic, [])),
        blocks: Map.put(around, position, break.state),
        entities: if(break[:entity], do: breaker(break[:entity], position), else: %{})
      })

    drawn(seed, items(table, seed, context))
  end

  defp items(table, seed, context),
    do: evaluate(seed, fn -> Tables.items({:ref, :table, table}, context) end)

  defp evaluate(seed, fun) when is_integer(seed),
    do: evaluate({:legacy, JavaRandom.new(Valimc.Blocks.Loot.seed(seed))}, fun)

  defp evaluate(random, fun), do: LootData.evaluate(random, fun)

  # A sequence's or a level's state is given back, not that of a seed.
  defp state({:legacy, _}, {:legacy, state}), do: state
  defp state({_, _}, state), do: state
  defp state(_seed, _state), do: nil

  # Nothing falls of an empty stack.
  defp drawn(seed, {:ok, stacks, random}) do
    stacks = Enum.reject(stacks, &is_nil/1)

    case state(seed, random) do
      nil -> {:ok, stacks}
      state -> {:ok, stacks, state}
    end
  end

  defp drawn(_seed, other), do: other

  defp place(opts) do
    %{
      dimension: Dimension.current(),
      luck: Keyword.get(opts, :luck, 0.0) * 1.0,
      structures: Keyword.get(opts, :structures, [{"*", nil}])
    }
  end

  defp middle({x, y, z}), do: {x + 0.5, y + 0.5, z + 0.5}

  defp dynamic(drops) do
    Map.new(drops, fn {name, items} ->
      {name, for(item <- items, do: if(is_binary(item), do: ItemStack.new(item, 1), else: item))}
    end)
  end

  # What breaks a block is only known to be there, or by its uuid.
  defp breaker(uuid, position) when is_binary(uuid), do: %{"this" => player(uuid, position)}
  defp breaker(_there, position), do: %{"this" => known(@player, position)}

  defp dead(death, {x, y, z}) do
    position = {x * 1.0, y * 1.0, z * 1.0}
    victim = known(Map.get(death, :type), position)

    fields =
      for {true, name} <- [{death[:on_fire], "Fire"}, {death[:baby], "IsBaby"}],
          into: %{},
          do: {name, {:byte, 1}}

    victim =
      Map.merge(victim, %{
        uuid: death[:uuid],
        data: fields,
        properties: Map.new(Map.get(death, :properties, [])),
        vehicle: death[:vehicle] && known(death.vehicle, position)
      })

    killer = if death[:killer], do: player(death.killer, position), else: known(@player, position)

    entities =
      for {name, entity} <- [
            {"attacker", attacker(death, :attacker, killer, position)},
            {"direct_attacker", attacker(death, :direct_attacker, killer, position)},
            {"attacking_player", if(death[:killed_by_player], do: killer)}
          ],
          entity != nil,
          into: %{"this" => victim},
          do: {name, entity}

    context = %{origin: position, entities: entities}

    case death[:source] do
      %{} = source ->
        properties = Map.new(Map.get(source, :properties, []))

        by = fn type ->
          type && %{known(type, position) | properties: properties}
        end

        Map.put(context, :source, %{
          type: source[:type],
          tags: source.tags,
          direct: by.(source.direct),
          source: by.(source.source),
          is_direct: source.is_direct
        })

      nil ->
        context
    end
  end

  defp attacker(death, key, killer, position) do
    case Map.get(death, key, :none) do
      :none ->
        nil

      stack ->
        type = death[:"#{key}_type"] || @player
        entity = if type == @player, do: killer, else: known(type, position)
        %{entity | slots: %{98 => stack}}
    end
  end

  defp player(uuid, position) do
    case PlayerList.find(uuid) do
      {_, row} -> %{known(@player, {row.x, row.y, row.z}) | uuid: uuid, name: row.name}
      nil -> %{known(@player, position) | uuid: uuid}
    end
  end

  defp known(type, {x, y, z}) do
    %{
      kind: :known,
      type: type,
      x: x,
      y: y,
      z: z,
      dimension: Dimension.current(),
      uuid: nil,
      name: nil,
      data: %{},
      slots: %{},
      properties: %{},
      vehicle: nil
    }
  end
end
