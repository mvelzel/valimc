defmodule Valimc.World.Maps.MapHolders do
  @moduledoc """
  A map with those who look at it, and its tick (VMC-051d1): `MapItem`'s
  `inventoryTick` and `HoldingPlayer`. Each player who carries a copy is
  marked on it, one who holds it draws, and each gets what is new to them: the
  colours changed since their last packet as one rectangle, and the marks at
  most every fifth tick that has news of them.

  Those who see the map in an item frame (VMC-051d3) are not marked and draw
  nothing; each frame gives them what is new every tenth tick
  (`ServerEntity.sendChanges`). A map rests (`resting`) while nobody carries it
  and they all have seen what there is.

  A value: the shard that owns the map (`Valimc.World.Maps.MapShard`) gives each
  tick the holders' rows and a function that draws.
  """
  alias Valimc.Protocol.MapPackets
  alias Valimc.World.Maps.MapData

  @whole {0, 0, 127, 127}

  @enforce_keys [:id, :data]
  defstruct [:id, :data, holders: [], hidden: MapSet.new(), seen: 0, resting: false]

  # Every how many ticks a frame shows its map.
  @frame_ticks 10

  @doc "A player starts to look at the map; one who already does keeps what they have seen."
  def join(map, uuid) do
    map = %{map | resting: false}

    if Enum.any?(map.holders, &(&1.uuid == uuid)),
      do: map,
      else: %{map | holders: map.holders ++ [holder(uuid)]}
  end

  defp holder(uuid) do
    %{
      uuid: uuid,
      name: nil,
      connection: nil,
      step: 0,
      rectangle: @whole,
      news: true,
      tick: 0
    }
  end

  @doc "The row of a player who only sees the map in frames, of what `Maps.watch/3` wrote."
  def watcher(seen) do
    Map.merge(seen, %{
      name: nil,
      dimension: nil,
      at: nil,
      yaw: nil,
      hidden: false,
      count: 0,
      held: 0
    })
  end

  @doc "The map with `data`, changed between its ticks."
  def put(%{data: %{colours: same}} = map, %{colours: same} = data),
    do: %{map | data: data, resting: false}

  def put(map, data) do
    holders = for holder <- map.holders, do: %{holder | rectangle: @whole}
    %{map | data: data, holders: holders, resting: false}
  end

  @doc """
  One tick at game time `time`. `rows` gives each holder's row (`uuid =>
  row`): `name`, `dimension`, `at` (`{x, z}`), `yaw`, `count` (stacks of the
  map), `held` (hands holding it), `frames` (the entity ids of those it sees
  the map in), `hidden`, `marks` (what the stacks point at) and `connection`;
  a holder without one is no longer there. `draw` is called with the
  data, the row and the step for each hand holding the map and answers
  `{data, rectangle}` (nil when nothing changed). Answers the map and the
  packets, `{uuid, packet}` in order.
  """
  def tick(map, rows, time, draw) do
    before = map.data

    # Who no longer carries it is no longer marked on it.
    data =
      for %{name: name, uuid: uuid} <- map.holders,
          name != nil and name != rows[uuid][:name],
          reduce: before,
          do: (data -> MapData.unmark(data, name))

    data =
      if rem(time, @frame_ticks) == 0 and MapData.spins?(data),
        do: MapData.spin(data, time),
        else: data

    holders =
      for holder <- map.holders, row = rows[holder.uuid], do: returned(holder, row)

    data = Enum.reduce(holders, data, &mark(&2, rows[&1.uuid], time))
    {holders, data} = Enum.map_reduce(holders, data, &draw(&1, &2, rows[&1.uuid], draw))
    drawn = for %{drawn: rectangle} <- holders, rectangle != nil, do: rectangle

    hidden =
      for holder <- holders, rows[holder.uuid].hidden, into: MapSet.new(), do: holder.name

    news = data.version != map.seen or hidden != map.hidden

    {holders, packets} =
      Enum.flat_map_reduce(holders, [], fn holder, packets ->
        rectangle = Enum.reduce(drawn, holder.rectangle, &union/2)

        holder = %{
          Map.delete(holder, :drawn)
          | rectangle: rectangle,
            news: holder.news or news
        }

        hidden = MapSet.delete(hidden, holder.name)
        row = rows[holder.uuid]
        count = row.count + Enum.count(row.frames, &(rem(&1 + time, @frame_ticks) == 0))
        {holder, new} = packets(holder, map.id, data, hidden, count, [])
        {[holder], Enum.reverse(new, packets)}
      end)

    resting =
      not MapData.spins?(data) and
        Enum.all?(holders, fn holder ->
          rows[holder.uuid].count == 0 and holder.rectangle == nil and not holder.news
        end)

    map = %{map | data: data, holders: holders, hidden: hidden, seen: data.version}
    {%{map | resting: resting}, Enum.reverse(packets)}
  end

  # A player who left and is back has seen nothing yet.
  defp returned(%{connection: before} = holder, %{connection: connection, name: name}) do
    holder = if before in [nil, connection], do: holder, else: holder(holder.uuid)
    %{holder | connection: connection, name: name}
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
