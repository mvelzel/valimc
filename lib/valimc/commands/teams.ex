defmodule Valimc.Commands.Teams do
  @moduledoc "`/team` and `/teammsg` (VMC-052b), vanilla's `TeamCommand` and `TeamMsgCommand`."
  alias Valimc.Commands.{Chat, ComponentResolver, Feedback, ScoreHolders, Source, Targets}
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.Scoreboard, as: Board
  alias Valimc.World.Scoreboard.Names

  def team(%{"team" => name, literals: ["list"]}, source) do
    team = team!(name)

    case Board.members(name) do
      [] ->
        say(source, "commands.team.list.members.empty", [Names.team(team)], false)
        0

      members ->
        # `formatList` of names: sorted, in green.
        names = members |> Enum.map(&(&1 |> Text.literal() |> Text.color("green"))) |> Text.join()

        say(
          source,
          "commands.team.list.members.success",
          [Names.team(team), length(members), names],
          false
        )

        length(members)
    end
  end

  def team(%{literals: ["list"]}, source) do
    teams = Board.teams()

    if teams == [] do
      say(source, "commands.team.list.teams.empty", [], false)
    else
      names = teams |> Enum.map(&Names.team/1) |> Text.join()
      say(source, "commands.team.list.teams.success", [length(teams), names], false)
    end

    length(teams)
  end

  def team(%{"team" => name, literals: ["add"]} = arguments, source) do
    display =
      if arguments["displayName"],
        do: ComponentResolver.resolve(arguments["displayName"], source),
        else: Text.literal(name)

    team = run!(:add_team, [name, display])
    say(source, "commands.team.add.success", [Names.team(team)])
    length(Board.teams())
  end

  def team(%{"team" => name, literals: ["remove"]}, source) do
    team = run!(:remove_team, [name])
    say(source, "commands.team.remove.success", [Names.team(team)])
    length(Board.teams())
  end

  def team(%{"team" => name, literals: ["empty"]}, source) do
    team = team!(name)

    case run!(:empty_team, [name]) do
      0 ->
        Error.fail!("commands.team.empty.unchanged")

      count ->
        say(source, "commands.team.empty.success", [count, Names.team(team)])
        count
    end
  end

  def team(%{"team" => name, literals: ["join"]} = arguments, source) do
    team!(name)

    holders =
      if arguments["members"],
        do: ScoreHolders.all(source, arguments["members"]),
        else: [ScoreHolders.holder(Source.entity!(source))]

    team = run!(:join_team, [name, Enum.map(holders, & &1.name)])

    Feedback.tracked(source, Enum.map(holders, &{&1, 1}), "commands.team.join.success",
      single: fn holder, _ -> [ScoreHolders.feedback(holder), Names.team(team)] end,
      multiple: &[&1, Names.team(team)]
    )
  end

  def team(%{"members" => members, literals: ["leave"]}, source) do
    holders = ScoreHolders.all(source, members)
    left = Board.run(:leave_teams, [Enum.map(holders, & &1.name)])

    Feedback.tracked(
      source,
      for({holder, left} <- Enum.zip(holders, left), do: {holder, if(left, do: 1, else: 0)}),
      "commands.team.leave.success",
      single: fn holder, _ -> [ScoreHolders.feedback(holder)] end,
      multiple: &[&1]
    )
  end

  def team(%{"team" => name, literals: ["modify", option | rest]} = arguments, source) do
    team = team!(name)
    modify(option, rest, team, arguments, source)
  end

  defp modify("displayName", _, team, arguments, source) do
    display = ComponentResolver.resolve(arguments["displayName"], source)
    if display == team.display, do: Error.fail!("commands.team.option.name.unchanged")
    team = run!(:modify_team, [team.name, :display, display])
    say(source, "commands.team.option.name.success", [Names.team(team)])
    0
  end

  defp modify("color", rest, team, arguments, source) do
    color = if rest == ["reset"], do: nil, else: arguments["value"]
    if color == team.color, do: Error.fail!("commands.team.option.color.unchanged")
    team = run!(:modify_team, [team.name, :color, color])

    if color,
      do: say(source, "commands.team.option.color.success", [Names.team(team), color]),
      else: say(source, "commands.team.option.color.clear.success", [Names.team(team)])

    0
  end

  defp modify(option, _, team, %{"allowed" => allowed}, source)
       when option in ["friendlyFire", "seeFriendlyInvisibles"] do
    {field, key} =
      if option == "friendlyFire",
        do: {:friendly_fire, "commands.team.option.friendlyfire."},
        else: {:see_invisible, "commands.team.option.seeFriendlyInvisibles."}

    if Map.fetch!(team, field) == allowed,
      do: Error.fail!(key <> if(allowed, do: "alreadyEnabled", else: "alreadyDisabled"))

    run!(:modify_team, [team.name, field, allowed])
    say(source, key <> if(allowed, do: "enabled", else: "disabled"), [Names.team(team)])
    0
  end

  # `Team.Visibility` and `Team.CollisionRule`, with their display names.
  @visibility %{
    "always" => {:always, "team.visibility.always"},
    "never" => {:never, "team.visibility.never"},
    "hideForOtherTeams" => {:hide_for_other_teams, "team.visibility.hideForOtherTeams"},
    "hideForOwnTeam" => {:hide_for_own_team, "team.visibility.hideForOwnTeam"}
  }
  @collision %{
    "always" => {:always, "team.collision.always"},
    "never" => {:never, "team.collision.never"},
    "pushOtherTeams" => {:push_other_teams, "team.collision.pushOtherTeams"},
    "pushOwnTeam" => {:push_own_team, "team.collision.pushOwnTeam"}
  }
  @rules %{
    "nametagVisibility" => {:nametag, @visibility},
    "deathMessageVisibility" => {:death, @visibility},
    "collisionRule" => {:collision, @collision}
  }

  defp modify(option, [value], team, _arguments, source) when is_map_key(@rules, option) do
    {field, values} = @rules[option]
    {value, shown} = values[value]
    key = "commands.team.option.#{option}."
    if Map.fetch!(team, field) == value, do: Error.fail!(key <> "unchanged")
    run!(:modify_team, [team.name, field, value])
    say(source, key <> "success", [Names.team(team), Text.translatable(shown)])
    0
  end

  defp modify(option, _, team, arguments, source) when option in ["prefix", "suffix"] do
    component = ComponentResolver.resolve(arguments[option], source)
    field = if option == "prefix", do: :prefix, else: :suffix
    run!(:modify_team, [team.name, field, component])
    say(source, "commands.team.option.#{option}.success", [component], false)
    1
  end

  @doc "`/teammsg <message>`: chat to the source's team, the source included."
  def teammsg(%{"message" => message}, source) do
    entity = Source.entity!(source)

    team =
      Board.team_of(ScoreHolders.holder(entity).name) ||
        Error.fail!("commands.teammsg.failed.noteam")

    receivers =
      for player <- Targets.online(),
          Source.self?(source, player) or
            match?(%{name: name} when name == team.name, Board.team_of(player.name)),
          do: player

    if receivers != [] do
      content = Chat.resolve(source, message)

      target =
        Names.team(team)
        |> Text.style([
          {"hover_event", Text.show_text(Text.translatable("chat.type.team.hover"))},
          {"click_event", Text.suggest_command("/teammsg ")}
        ])

      for player <- receivers do
        direction = if Source.self?(source, player), do: "outgoing", else: "incoming"
        type = "minecraft:team_msg_command_" <> direction
        packet = Chat.disguised(content, type, Source.display_name(source), target)
        Valimc.Player.PlayerList.deliver(player.pid, {:packet, packet})
      end
    end

    length(receivers)
  end

  defp team!(name), do: Board.team(name) || Error.fail!("team.notFound", [name])

  defp run!(operation, [name | _] = arguments) do
    case Board.run(operation, arguments) do
      {:ok, value} -> value
      {:error, :duplicate} -> Error.fail!("commands.team.add.duplicate")
      {:error, :no_team} -> Error.fail!("team.notFound", [name])
    end
  end

  defp say(source, key, args, broadcast \\ true),
    do: Feedback.success(source, Text.translatable(key, args), broadcast)
end
