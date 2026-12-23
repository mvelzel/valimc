defmodule Valimc.World.Maps.MapHolders do
  @moduledoc """
  A map with those who look at it, and its tick (VMC-051d1): `MapItem`'s
  `inventoryTick` and `HoldingPlayer`. Each player who carries a copy is
  marked on it, one who holds it draws, and each gets what is new to them: the
  colours changed since their last packet as one rectangle, and the marks at
  most every fifth tick that has news of them.

  A value: the shard that owns the map (`Valimc.World.Maps.Shard`) gives each
  tick the carriers' rows and a function that draws.
  """
  alias Valimc.Protocol.MapPackets
  alias Valimc.World.Maps.MapData

  @whole {0, 0, 127, 127}

  @enforce_keys [:id, :data]
  defstruct [:id, :data, holders: [], hidden: MapSet.new()]

  @doc "A player starts to look at the map; one who already does keeps what they have seen."
  def join(map, uuid) do
    if Enum.any?(map.holders, &(&1.uuid == uuid)) do
      map
    else
      holder = %{uuid: uuid, name: nil, step: 0, rectangle: @whole, news: true, tick: 0}
      %{map | holders: map.holders ++ [holder]}
    end
  end

  @doc """
  One tick at game time `time`. `rows` gives each holder's row (`uuid =>
  row`): `name`, `dimension`, `at` (`{x, z}`), `yaw`, `count` (stacks of the
  map), `held` (hands holding it), `hidden` and `marks` (what the stacks point
  at); a holder without one is no longer there. `draw` is called with the
  data, the row and the step for each hand holding the map and answers
  `{data, rectangle}` (nil when nothing changed). Answers the map and the
  packets, `{uuid, packet}` in order.
  """
  def tick(map, rows, time, draw) do
    {holders, gone} = Enum.split_with(map.holders, &is_map_key(rows, &1.uuid))
    holders = for holder <- holders, do: %{holder | name: rows[holder.uuid].name}
    before = map.data

    data =
      Enum.reduce(gone, before, fn holder, data -> MapData.unmark(data, holder.name) end)

    data = Enum.reduce(holders, data, &mark(&2, rows[&1.uuid], time))
    {holders, data} = Enum.map_reduce(holders, data, &draw(&1, &2, rows[&1.uuid], draw))
    drawn = for %{drawn: rectangle} <- holders, rectangle != nil, do: rectangle

    hidden =
      for holder <- holders, rows[holder.uuid].hidden, into: MapSet.new(), do: holder.name

    news = data.version != before.version or hidden != map.hidden

    {holders, packets} =
      Enum.flat_map_reduce(holders, [], fn holder, packets ->
        rectangle = Enum.reduce(drawn, holder.rectangle, &union/2)

        holder = %{
          Map.delete(holder, :drawn)
          | rectangle: rectangle,
            news: holder.news or news
        }

        hidden = MapSet.delete(hidden, holder.name)
        count = rows[holder.uuid].count
        {holder, new} = packets(holder, map.id, data, hidden, count, [])
        {[holder], Enum.reverse(new, packets)}
      end)

    {%{map | data: data, holders: holders, hidden: hidden}, Enum.reverse(packets)}
  end

  # What a stack of the map in the inventory marks: its player, and where it
  # points to.
  defp mark(data, row, time) do
    data =
      if data.tracking and row.dimension == data.dimension,
        do: MapData.mark(data, "minecraft:player", row.name, row.at, row.yaw, nil, time),
        else: data

    Enum.reduce(row.marks, data, fn {key, type, x, z, rotation}, data ->
      if is_map_key(data.marks, key),
        do: data,
        else: MapData.mark(data, type, key, {x, z}, rotation, nil, time)
    end)
  end

  defp draw(holder, %{locked: locked, dimension: here} = data, row, _draw)
       when locked or row.held == 0 or row.dimension != here,
       do: {Map.put(holder, :drawn, nil), data}

  defp draw(holder, data, row, draw) do
    {data, step, rectangle} =
      Enum.reduce(1..row.held, {data, holder.step, nil}, fn _, {data, step, rectangle} ->
        {data, changed} = draw.(data, row, step + 1)
        {data, step + 1, union(changed, rectangle)}
      end)

    {Map.put(%{holder | step: step}, :drawn, rectangle), data}
  end

  defp union(nil, other), do: other
  defp union(other, nil), do: other

  defp union({a, b, c, d}, {e, f, g, h}), do: {min(a, e), min(b, f), max(c, g), max(d, h)}

  # Each stack asks for a packet of its own.
  defp packets(holder, _id, _data, _hidden, 0, packets), do: {holder, packets}

  defp packets(holder, id, data, hidden, count, packets) do
    patch = if holder.rectangle, do: MapData.patch(data, holder.rectangle)
    marks = if holder.news and rem(holder.tick, 5) == 0, do: MapData.shown(data, hidden)

    holder = %{
      holder
      | rectangle: nil,
        news: holder.news and marks == nil,
        tick: if(holder.news, do: holder.tick + 1, else: holder.tick)
    }

    packets =
      if patch || marks,
        do: [
          {holder.uuid, MapPackets.update(id, data.scale, data.locked, marks, patch)} | packets
        ],
        else: packets

    packets(holder, id, data, hidden, count - 1, packets)
  end
end
