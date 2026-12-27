defmodule Valimc.Session.LocatorBar do
  @moduledoc """
  One player's locator bar (VMC-097g): what of its dimension's waypoints
  (`Valimc.World.Waypoints`) its client is told, as vanilla's
  `ServerWaypointManager` and `WaypointTransmitter` have it.

  The connection works it out itself, once a tick, from the published rows
  and its own place and view. Which waypoints its client knows, and as what,
  is in `known`, which native code keeps and compares with the rows
  (`valimc_core::waypoints`): among two hundred who walk, forty thousand
  each tick (VMC-100). It is this connection's alone.
  """
  alias Valimc.Native
  alias Valimc.Protocol.Data
  alias Valimc.World.{GameRules, Waypoints}

  defstruct me: nil, known: nil, revision: nil

  @packet Data.id(:play, :clientbound, "waypoint")

  @doc """
  The bar a tick later, and its packets in order, framed for a socket with the
  compression `threshold`. `player` is the connection's own (`receive_range`
  with it) and `view` its chunk view; a player new in a level, who has none
  yet, waits for it. The rows may be as they were `age` ms ago.
  """
  def tick(bar, player, view, threshold \\ nil, age \\ 0)
  def tick(bar, _player, nil, _threshold, _age), do: {bar, []}

  def tick(%__MODULE__{} = bar, player, view, threshold, age) do
    if bar.me == nil and Waypoints.count() == 0,
      do: {bar, []},
      else: turn(bar, me(player, view), GameRules.get(:locator_bar), threshold, age)
  end

  # `removePlayer`, `breakAllConnections`.
  defp turn(bar, %{range: range}, on, threshold, _age) when not on or range <= 0,
    do: clear(bar, threshold)

  defp turn(bar, me, _on, threshold, age) do
    {revision, rows} = Waypoints.packed(me.dimension, age)

    cond do
      bar.me == me and bar.revision == revision ->
        {bar, []}

      bar.me != nil and bar.me.dimension != me.dimension ->
        {bar, gone} = clear(bar, threshold)
        {bar, packets} = look(bar, me, revision, rows, threshold)
        {bar, gone ++ packets}

      true ->
        look(bar, me, revision, rows, threshold)
    end
  end

  defp look(bar, me, revision, rows, threshold) do
    known = bar.known || Native.locator_bar()
    {x, y, z} = me.at
    {centre, distance} = me.view
    at = {x * 1.0, y * 1.0, z * 1.0}
    receiver = {me.uuid, at, me.spectator, me.range * 1.0, centre, distance}
    packets = Native.locator_bar_tick(known, rows, receiver, @packet, threshold)
    {%{bar | me: me, known: known, revision: revision}, packets}
  end

  @doc "The bar as its player leaves its level (a respawn, a travel): all gone, and the packets."
  def clear(bar, threshold \\ nil)
  def clear(%__MODULE__{known: nil} = bar, _threshold), do: {bar, []}

  def clear(%__MODULE__{known: known}, threshold),
    do: {%__MODULE__{}, Native.locator_bar_clear(known, @packet, threshold)}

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
end
