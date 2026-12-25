defmodule Valimc.Session.LocatorBar do
  @moduledoc """
  One player's locator bar (VMC-097g): what of its dimension's waypoints
  (`Valimc.World.Waypoints`) its client is told, as vanilla's
  `ServerWaypointManager` and `WaypointTransmitter` have it.

  The connection works it out itself, once a tick, from the published rows
  and its own place and view. A waypoint is shown where the entity stands
  while its chunk is in view, else by its chunk, and past 332 blocks only by
  its direction. One that ignores the player (out of the lesser of the two
  ranges, a spectator, or the player's own mount) is not shown at all.

  `seen` holds, by uuid, a row looked at before and the link to it: `{icon,
  place}` as the client knows them, or nil while it is not shown. The row is
  the last but for where it stands, which is written only while the player
  itself stands still: two hundred that walk among each other would write
  forty thousand each tick (VMC-057b).
  """
  alias Valimc.Data.{Float32, Mth}
  alias Valimc.Player.ChunkView
  alias Valimc.Protocol.WaypointPackets
  alias Valimc.World.{GameRules, Waypoints}

  defstruct me: nil, seen: %{}, revision: nil

  # `WaypointTransmitter.isReallyFar`, and half a degree in radians.
  @far 332.0
  @turn Float32.round(0.008726646)
  # How near a limit (of squares) the float distance could differ on it.
  @slack 1.0e-5

  @doc """
  The bar a tick later, and its packets in order. `player` is the
  connection's own (`receive_range` with it) and `view` its chunk view; a
  player new in a level, who has none yet, waits for it.
  """
  def tick(bar, _player, nil), do: {bar, []}

  def tick(%__MODULE__{} = bar, player, view) do
    if bar.me == nil and Waypoints.count() == 0,
      do: {bar, []},
      else: turn(bar, me(player, view), GameRules.get(:locator_bar))
  end

  # `removePlayer`, `breakAllConnections`.
  defp turn(bar, %{range: range}, on) when not on or range <= 0, do: clear(bar)

  defp turn(bar, me, _on) do
    # Asked before the rows are read: a change between the two is seen at the next tick.
    revision = Waypoints.revision()

    if bar.me == me and bar.revision == revision,
      do: {bar, []},
      else: turned(%{bar | revision: revision}, me)
  end

  defp turned(bar, me) do
    {bar, before} = if elsewhere?(bar.me, me), do: clear(bar), else: {bar, []}
    rows = Waypoints.rows(me.dimension)

    # A move reaches vanilla's manager before the new view does.
    {bar, moved} =
      if bar.me != nil and bar.me.view != me.view and bar.me.at != me.at,
        do: look(bar, %{me | view: bar.me.view}, rows),
        else: {bar, []}

    {bar, packets} = look(bar, me, rows)
    {bar, before ++ moved ++ packets}
  end

  @doc "The bar as its player leaves its level (a respawn, a travel): all gone, and the packets."
  def clear(%__MODULE__{seen: seen}),
    do: {%__MODULE__{}, for({uuid, {_, link}} <- seen, link != nil, do: untrack(uuid))}

  defp me(player, view) do
    %{
      uuid: player.uuid,
      dimension: player.dimension,
      at: {player.x, player.y, player.z},
      spectator: Map.get(player, :spectator, false),
      range: Map.get(player, :receive_range, 0.0),
      view: view
    }
  end

  defp elsewhere?(nil, _me), do: false
  defp elsewhere?(last, me), do: last.dimension != me.dimension

  defp look(bar, me, rows) do
    still = bar.me == me
    # The receive range changed: `addPlayer`.
    again = bar.me != nil and bar.me.range != me.range

    own = me.uuid

    {seen, packets, kept} =
      Enum.reduce(rows, {bar.seen, [], 0}, fn row, {seen, packets, kept} = acc ->
        uuid = elem(elem(row, 0), 1)

        case seen do
          _ when uuid == own ->
            acc

          %{^uuid => {^row, _}} when still ->
            {seen, packets, kept + 1}

          %{^uuid => {last, link}} ->
            {next, sent} = follow(last, link, row, me, again)

            if still or next != link or elem(last, 2) != elem(row, 2) or
                 elem(last, 3) != elem(row, 3),
               do: {Map.put(seen, uuid, {row, next}), sent ++ packets, kept + 1},
               else: {seen, packets, kept + 1}

          _ ->
            {link, sent} = make(nil, row, me)
            {Map.put(seen, uuid, {row, link}), sent ++ packets, kept + 1}
        end
      end)

    {seen, gone} = if kept == map_size(seen), do: {seen, []}, else: gone(seen, rows, own)
    {%{bar | me: me, seen: seen}, gone ++ Enum.reverse(packets)}
  end

  defp gone(seen, rows, own) do
    here = rows |> MapSet.new(&elem(elem(&1, 0), 1)) |> MapSet.delete(own)
    {left, seen} = Map.split_with(seen, fn {uuid, _} -> uuid not in here end)
    {seen, for({uuid, {_, link}} <- left, link != nil, do: untrack(uuid))}
  end

  # The link to a waypoint seen before and its packets, the last one first.
  defp follow(last, link, row, me, again) do
    cond do
      elem(last, 2) != elem(row, 2) ->
        {link, sent} = drop(link, row)
        {next, made} = make(link, row, me)
        {next, made ++ sent}

      again or elem(last, 3) != elem(row, 3) ->
        make(link, row, me)

      link == nil ->
        make(nil, row, me)

      true ->
        update(link, row, me)
    end
  end

  # `updateConnection`. One made again just as it was is not sent again.
  defp update({icon, place} = link, row, me) do
    case still(place, row, me) do
      ^place ->
        {link, []}

      nil ->
        case place(row, me) do
          nil -> drop(link, row)
          next when {elem(row, 7), next} == link -> {link, []}
          next -> track({elem(row, 7), next}, row)
        end

      moved ->
        {{icon, moved}, [WaypointPackets.update(uuid(row), icon, moved)]}
    end
  end

  # Where a link that holds is now, or nil for a broken one (`isBroken`).
  defp still({:block, {x, y, z}} = place, row, me) do
    {bx, by, bz} = block = block(row)

    case abs(bx - x) + abs(by - y) + abs(bz - z) do
      steps when steps > 1 ->
        nil

      steps ->
        if ignored?(row, me), do: nil, else: if(steps == 1, do: {:block, block}, else: place)
    end
  end

  defp still({:chunk, {x, z} = last} = place, row, me) do
    {cx, cz} = chunk = chunk(row)
    steps = max(abs(cx - x), abs(cz - z))

    cond do
      steps > 1 or ignored?(row, me) or ChunkView.visible?(me.view, last) -> nil
      steps == 1 -> {:chunk, chunk}
      true -> place
    end
  end

  defp still({:azimuth, last} = place, row, me) do
    if ignored?(row, me) or ChunkView.visible?(me.view, chunk(row)) or not far?(row, me) do
      nil
    else
      angle = angle(row, me)
      if abs(Float32.round(angle - last)) > @turn, do: {:azimuth, angle}, else: place
    end
  end

  # `createConnection`.
  defp make(link, row, me) do
    case place(row, me) do
      nil -> drop(link, row)
      place -> track({elem(row, 7), place}, row)
    end
  end

  # `makeWaypointConnectionWith`.
  defp place(row, me) do
    cond do
      ignored?(row, me) -> nil
      far?(row, me) -> {:azimuth, angle(row, me)}
      not ChunkView.visible?(me.view, chunk(row)) -> {:chunk, chunk(row)}
      true -> {:block, block(row)}
    end
  end

  defp track({icon, place} = link, row),
    do: {link, [WaypointPackets.track(uuid(row), icon, place)]}

  defp drop(nil, _row), do: {nil, []}
  defp drop(_link, row), do: {nil, [untrack(uuid(row))]}

  defp untrack(uuid), do: WaypointPackets.untrack(uuid)

  # `doesSourceIgnoreReceiver`.
  defp ignored?(_row, %{spectator: true}), do: false
  defp ignored?(row, _me) when elem(row, 6), do: true

  defp ignored?(row, me),
    do:
      me.uuid in elem(row, 8) or compare(elem(row, 4), me.at, min(elem(row, 5), me.range)) != :lt

  defp far?(row, me), do: compare(elem(row, 4), me.at, @far) == :gt

  # `distanceTo`, a float, against `limit`. Only near it does the float matter.
  defp compare({ax, ay, az}, {bx, by, bz}, limit) do
    {dx, dy, dz} = {ax - bx, ay - by, az - bz}
    square = dx * dx + dy * dy + dz * dz
    bound = limit * limit

    cond do
      square < bound * (1.0 - @slack) ->
        :lt

      square > bound * (1.0 + @slack) ->
        :gt

      true ->
        [x, y, z] = for d <- [dx, dy, dz], do: Float32.round(Float32.round(d) * Float32.round(d))
        distance = Float32.round(:math.sqrt(Float32.round(Float32.round(x + y) + z)))
        if distance < limit, do: :lt, else: if(distance > limit, do: :gt, else: :eq)
    end
  end

  # From the waypoint to the player, a quarter turn on.
  defp angle(row, me) do
    {x, _, z} = elem(row, 4)
    {mx, _, mz} = me.at
    Float32.round(Mth.atan2(mx - x, -(mz - z)))
  end

  defp uuid(row), do: elem(elem(row, 0), 1)

  defp block(row) do
    {x, y, z} = elem(row, 4)
    {floor(x), floor(y), floor(z)}
  end

  defp chunk(row) do
    {x, _, z} = elem(row, 4)
    {div16(floor(x)), div16(floor(z))}
  end

  defp div16(block), do: Bitwise.bsr(block, 4)
end
