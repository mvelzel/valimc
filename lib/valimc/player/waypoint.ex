defmodule Valimc.Player.Waypoint do
  @moduledoc """
  What a player gives the locator bar (VMC-097g): its row of
  `Valimc.World.Waypoints`, and the receive range its own bar reads
  (`Valimc.Session.LocatorBar`).

  Once a tick the session compares what its ranges and icon come from with
  the last tick's. A change of either range or of its team is one of vanilla's
  events (`LivingEntity.onAttributeUpdated`, `ServerScoreboard`): the player is
  tracked, tracked anew or no longer tracked. While nobody else plays only
  those are written, not each step.
  """
  alias Valimc.Living.Armor
  alias Valimc.Player.{OwnAttributes, PlayerList}
  alias Valimc.World.{Scoreboard, Waypoints}

  @transmit "minecraft:waypoint_transmit_range"
  @receive "minecraft:waypoint_receive_range"

  defstruct from: nil,
            transmit: 0.0,
            receive: 0.0,
            tracked: false,
            team: nil,
            icon: nil,
            life: 0,
            made: 0,
            row: nil

  def new, do: %__MODULE__{}

  @doc "The range from which the player's own bar shows others."
  def receive_range(%{waypoint: %{receive: range}}), do: range

  @doc "The player's own icon."
  def icon(player), do: Map.get(player, :waypoint_icon) || Waypoints.default_icon()

  @doc "`/waypoint modify`: the player is no longer tracked, and again with the new icon."
  def change_icon(state, change) do
    icon = Waypoints.change_icon(icon(state.player), change)
    player = Map.put(state.player, :waypoint_icon, icon)
    PlayerList.update(state.connection, player)
    waypoint = %{state.waypoint | life: state.waypoint.life + 1}
    tick(%{state | player: player, waypoint: waypoint})
  end

  @doc "The player respawned: another entity to its watchers."
  def respawned(state), do: update_in(state.waypoint.life, &(&1 + 1))

  @doc "Bring the row up to date."
  def tick(%{waypoint: waypoint} = state) do
    player = state.player
    team = Scoreboard.teams_version()

    from =
      {Armor.equipment(state.inventory), player.living.effects,
       Valimc.Living.attributes(player.living), player.pose == :crouching, team, icon(player)}

    waypoint =
      if from == waypoint.from,
        do: waypoint,
        else: update(%{waypoint | from: from}, state)

    %{state | waypoint: publish(waypoint, state)}
  end

  defp update(waypoint, state) do
    player = state.player
    transmit = OwnAttributes.value(state, @transmit)
    receive_range = OwnAttributes.value(state, @receive)
    team = Scoreboard.team_of(player.name)

    # A range changed: `trackWaypoint` or `untrackWaypoint`. A player who
    # receives none is not tracked either (`removePlayer`).
    waypoint =
      if transmit != waypoint.transmit,
        do: tracked(%{waypoint | transmit: transmit}, transmit > 0),
        else: waypoint

    waypoint =
      if receive_range != waypoint.receive,
        do: tracked(%{waypoint | receive: receive_range}, receive_range > 0 and transmit > 0),
        else: waypoint

    made = if team != waypoint.team, do: waypoint.made + 1, else: waypoint.made
    icon = Waypoints.icon(icon(player), player.name)
    %{waypoint | team: team, made: made, icon: icon}
  end

  defp tracked(waypoint, tracked), do: %{waypoint | tracked: tracked, made: waypoint.made + 1}

  defp publish(%{tracked: false, row: nil} = waypoint, _state), do: waypoint

  defp publish(%{tracked: false, row: row} = waypoint, state) do
    Waypoints.delete(elem(row, 0), state.connection)
    %{waypoint | row: nil}
  end

  defp publish(%{row: last} = waypoint, state) do
    %{player: player, connection: connection} = state

    row =
      {{player.dimension, player.uuid}, connection, {connection, waypoint.life, icon(player)},
       waypoint.made, {player.x, player.y, player.z}, waypoint.transmit,
       player.game_mode.current == :spectator, waypoint.icon, []}

    cond do
      row == last ->
        waypoint

      last != nil and PlayerList.count() < 2 and moved_only?(last, row) ->
        waypoint

      true ->
        if last != nil and elem(last, 0) != elem(row, 0),
          do: Waypoints.delete(elem(last, 0), connection)

        Waypoints.put(row)
        %{waypoint | row: row}
    end
  end

  defp moved_only?(last, row), do: put_elem(last, 4, elem(row, 4)) == row
end
