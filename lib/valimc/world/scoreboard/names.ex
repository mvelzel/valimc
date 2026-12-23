defmodule Valimc.World.Scoreboard.Names do
  @moduledoc """
  Names as the scoreboard shows them (VMC-052b): objectives and teams in
  square brackets, and entities dressed by their team (`PlayerTeam.
  formatNameForTeam`: its prefix, suffix and colour around the name).

  A score holder is `%{name, label}`: the name its scores are kept under, and
  what it is: `{:player, uuid}`, `{:entity, type, uuid, name}` (`name` its
  `getName()`), or nil for a bare name.
  """
  alias Valimc.Text
  alias Valimc.World.Scoreboard

  @doc "An online player's holder."
  def player_holder(name, uuid), do: %{name: name, label: {:player, uuid}}

  @doc "A non-player entity's holder: vanilla keeps its scores under its UUID."
  def entity_holder(type, uuid, name),
    do: %{name: Valimc.Data.UUID.to_string(uuid), label: {:entity, type, uuid, name}}

  @doc "A holder that is only a name."
  def name_holder(name), do: %{name: name, label: nil}

  @doc "`Player.getDisplayName`, dressed by the team the player is on now."
  def player(name, uuid), do: display(player_holder(name, uuid), Scoreboard.team_of(name))

  @doc "`Entity.getDisplayName` of a body, dressed by the team it is on now."
  def entity(type, uuid, name) do
    holder = entity_holder(type, uuid, name)
    display(holder, Scoreboard.team_of(holder.name))
  end

  @doc "`ScoreHolder.getDisplayName` for a holder on `team` (nil: none); nil for a bare name."
  def display(%{label: nil}, _team), do: nil

  def display(%{name: name, label: {:player, uuid}}, team),
    do: Text.player_name(name, uuid, member(team, Text.literal(name)))

  def display(%{name: id, label: {:entity, type, uuid, name}}, team) do
    member(team, name)
    |> Text.style([{"insertion", id}, {"hover_event", Text.show_entity(type, uuid, name)}])
  end

  @doc "`ScoreHolder.getFeedbackDisplayName`: its display name, the scoreboard name on hover."
  def feedback(holder, team) do
    case display(holder, team) do
      nil -> Text.literal(holder.name)
      display -> hover(display, holder.name)
    end
  end

  @doc "`PlayerTeam.formatNameForTeam`: `name` as a member of `team` (nil: none)."
  def member(nil, name), do: name

  def member(team, name) do
    Text.empty()
    |> Text.append(team.prefix)
    |> Text.append(name)
    |> Text.append(team.suffix)
    |> color(team)
  end

  @doc "`Objective.getFormattedDisplayName`."
  def objective(objective), do: brackets(hover(objective.display, objective.name))

  @doc "`PlayerTeam.getFormattedDisplayName`."
  def team(team) do
    team.display
    |> Text.style([{"insertion", team.name}])
    |> hover(team.name)
    |> brackets()
    |> color(team)
  end

  defp color(component, %{color: nil}), do: component
  defp color(component, %{color: color}), do: Text.color(component, color)

  defp brackets(component), do: Text.translatable("chat.square_brackets", [component])

  defp hover(component, text),
    do: Text.style(component, [{"hover_event", Text.show_text(Text.literal(text))}])
end
