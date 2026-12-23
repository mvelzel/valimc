defmodule Valimc.World.Scoreboard.Packets do
  @moduledoc "The scoreboard's packets (VMC-052b), as vanilla's `ServerScoreboard` sends them."
  alias Valimc.Protocol.{Packets, Wire}
  alias Valimc.Text
  alias Valimc.World.Scoreboard.Criteria

  # `DisplaySlot`, by network id.
  @slots ~w(list sidebar below_name) ++ Enum.map(Criteria.colors(), &"sidebar.team.#{&1}")
  @slot_ids @slots |> Enum.with_index() |> Map.new()
  @color_ids Criteria.colors() |> Enum.with_index() |> Map.new()
  @visibility %{always: 0, never: 1, hide_for_other_teams: 2, hide_for_own_team: 3}
  @collision %{always: 0, never: 1, push_other_teams: 2, push_own_team: 3}

  @doc "The display slots, in network id order."
  def slots, do: @slots

  def objective_added(objective), do: objective(objective, 0)
  def objective_changed(objective), do: objective(objective, 2)
  def objective_removed(name), do: packet("set_objective", [Wire.string(name), <<1>>])

  defp objective(objective, method) do
    packet("set_objective", [
      Wire.string(objective.name),
      <<method>>,
      component(objective.display),
      Wire.varint(if(objective.render == :hearts, do: 1, else: 0)),
      optional(objective.format, &format/1)
    ])
  end

  @doc "`slot` shows the objective named `name`, or nothing (nil)."
  def display(slot, name),
    do:
      packet("set_display_objective", [
        Wire.varint(Map.fetch!(@slot_ids, slot)),
        Wire.string(name || "")
      ])

  def score(holder, objective, score) do
    packet("set_score", [
      Wire.string(holder),
      Wire.string(objective),
      Wire.varint(score.value),
      optional(score.display, &component/1),
      optional(score.format, &format/1)
    ])
  end

  @doc "`holder` has no score in `objective` anymore, in none for nil."
  def score_reset(holder, objective),
    do: packet("reset_score", [Wire.string(holder), optional(objective, &Wire.string/1)])

  def team_added(team, members), do: team(team, 0, members(members))
  def team_changed(team), do: team(team, 2, [])
  def team_removed(name), do: packet("set_player_team", [Wire.string(name), <<1>>])

  def team_joined(name, member),
    do: packet("set_player_team", [Wire.string(name), <<3>>, members([member])])

  def team_left(name, member),
    do: packet("set_player_team", [Wire.string(name), <<4>>, members([member])])

  defp team(team, method, members) do
    options = if(team.friendly_fire, do: 1, else: 0) + if(team.see_invisible, do: 2, else: 0)

    packet("set_player_team", [
      Wire.string(team.name),
      <<method>>,
      component(team.display),
      component(team.prefix),
      component(team.suffix),
      Wire.varint(Map.fetch!(@visibility, team.nametag)),
      Wire.varint(Map.fetch!(@collision, team.collision)),
      optional(team.color, &Wire.varint(Map.fetch!(@color_ids, &1))),
      <<options>>,
      members
    ])
  end

  defp members(names), do: [Wire.varint(length(names)), Enum.map(names, &Wire.string/1)]

  # `NumberFormatTypes`, in registry order.
  defp format(:blank), do: Wire.varint(0)
  defp format({:styled, style}), do: [Wire.varint(1), component({:compound, style})]
  defp format({:fixed, contents}), do: [Wire.varint(2), component(contents)]

  defp optional(nil, _encode), do: <<0>>
  defp optional(value, encode), do: [<<1>>, encode.(value)]

  defp component(tag), do: Wire.text_component(Text.encode(tag))

  # One binary, shared by every connection it goes to.
  defp packet(name, payload), do: Packets.packet(name, IO.iodata_to_binary(payload))
end
