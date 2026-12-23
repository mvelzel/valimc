defmodule Valimc.Commands.Scoreboard do
  @moduledoc """
  `/scoreboard` and `/trigger` (VMC-052b), vanilla's `ScoreboardCommand` and
  `TriggerCommand`. Each command is one operation of the board's owner
  (`Valimc.World.Scoreboard.run/2`), so commands at the same time never see
  half of each other.
  """
  alias Valimc.Commands.{ComponentResolver, Feedback, ScoreHolders, Source}
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.Scoreboard, as: Board
  alias Valimc.World.Scoreboard.{Criteria, Names}

  def scoreboard(%{literals: ["objectives", action | rest]} = arguments, source),
    do: objectives(action, rest, arguments, source)

  def scoreboard(%{literals: ["players", action | rest]} = arguments, source),
    do: players(action, rest, arguments, source)

  # ---- objectives ----

  defp objectives("list", _, _, source) do
    case Board.objectives() do
      [] ->
        say(source, "commands.scoreboard.objectives.list.empty", [], false)

      objectives ->
        names = objectives |> Enum.map(&Names.objective/1) |> Text.join()

        say(
          source,
          "commands.scoreboard.objectives.list.success",
          [length(objectives), names],
          false
        )
    end

    length(Board.objectives())
  end

  defp objectives("add", _, %{"objective" => name, "criteria" => criteria} = arguments, source) do
    display =
      if arguments["displayName"],
        do: ComponentResolver.resolve(arguments["displayName"], source),
        else: Text.literal(name)

    objective = run!(:add_objective, [name, criteria, display])
    say(source, "commands.scoreboard.objectives.add.success", [Names.objective(objective)])
    length(Board.objectives())
  end

  defp objectives("remove", _, %{"objective" => name}, source) do
    objective = run!(:remove_objective, [name])
    say(source, "commands.scoreboard.objectives.remove.success", [Names.objective(objective)])
    length(Board.objectives())
  end

  defp objectives("setdisplay", _, %{"slot" => slot, "objective" => name}, source) do
    objective = objective!(name)

    if Board.displayed(slot) == name,
      do: Error.fail!("commands.scoreboard.objectives.display.alreadySet")

    run!(:display_objective, [slot, name])
    say(source, "commands.scoreboard.objectives.display.set", [slot, objective.display])
    0
  end

  defp objectives("setdisplay", _, %{"slot" => slot}, source) do
    if Board.displayed(slot) == nil,
      do: Error.fail!("commands.scoreboard.objectives.display.alreadyEmpty")

    Board.run(:display_objective, [slot, nil])
    say(source, "commands.scoreboard.objectives.display.cleared", [slot])
    0
  end

  defp objectives("modify", [option | rest], %{"objective" => name} = arguments, source) do
    objective = objective!(name)
    prefix = "commands.scoreboard.objectives.modify."

    case option do
      "displayname" ->
        display = ComponentResolver.resolve(arguments["displayName"], source)

        if display != objective.display do
          objective = run!(:modify_objective, [name, :display, display])
          say(source, prefix <> "displayname", [name, Names.objective(objective)])
        end

      "displayautoupdate" ->
        value = arguments["value"]

        if value != objective.auto do
          run!(:modify_objective, [name, :auto, value])
          key = if value, do: "enable", else: "disable"

          say(source, prefix <> "displayAutoUpdate." <> key, [name, Names.objective(objective)])
        end

      "rendertype" ->
        value = if rest == ["hearts"], do: :hearts, else: :integer

        if value != objective.render do
          run!(:modify_objective, [name, :render, value])
          say(source, prefix <> "rendertype", [Names.objective(objective)])
        end

      "numberformat" ->
        format = number_format(rest, arguments, source)
        run!(:modify_objective, [name, :format, format])
        key = if format, do: "objectiveFormat.set", else: "objectiveFormat.clear"
        say(source, prefix <> key, [name])
    end

    0
  end

  defp number_format([], _arguments, _source), do: nil
  defp number_format(["blank"], _arguments, _source), do: :blank
  defp number_format(["styled"], %{"style" => style}, _source), do: {:styled, style}

  defp number_format(["fixed"], %{"contents" => contents}, source),
    do: {:fixed, ComponentResolver.resolve(contents, source)}

  # ---- players ----

  defp players("list", _, %{"target" => target}, source) do
    holder = ScoreHolders.one(source, target)
    name = ScoreHolders.feedback(holder)
    scores = Board.scores(holder.name) || %{}

    if scores == %{} do
      say(source, "commands.scoreboard.players.list.entity.empty", [name], false)
    else
      say(
        source,
        "commands.scoreboard.players.list.entity.success",
        [name, map_size(scores)],
        false
      )

      for {objective, score} <- Enum.sort(scores),
          objective = Board.objective(objective),
          do:
            say(
              source,
              "commands.scoreboard.players.list.entity.entry",
              [Names.objective(objective), score.value],
              false
            )
    end

    map_size(scores)
  end

  defp players("list", _, _, source) do
    holders = Board.holders()

    if holders == [] do
      say(source, "commands.scoreboard.players.list.empty", [], false)
    else
      names = holders |> Enum.map(&Text.literal/1) |> Text.join()
      say(source, "commands.scoreboard.players.list.success", [length(holders), names], false)
    end

    length(holders)
  end

  defp players("get", _, %{"target" => target, "objective" => name}, source) do
    holder = ScoreHolders.one(source, target)
    objective = objective!(name)

    case Board.score(holder.name, name) do
      nil ->
        Error.fail!("commands.scoreboard.players.get.null", [name, ScoreHolders.feedback(holder)])

      score ->
        say(
          source,
          "commands.scoreboard.players.get.success",
          [ScoreHolders.feedback(holder), score.value, Names.objective(objective)],
          false
        )

        score.value
    end
  end

  defp players("set", _, %{"targets" => targets, "objective" => name, "score" => value}, source) do
    holders = ScoreHolders.all(source, targets)
    objective = writable!(name)
    run!(:set_scores, [holders, name, value])
    shown = Names.objective(objective)

    Feedback.tracked(
      source,
      Enum.map(holders, &{&1, value}),
      "commands.scoreboard.players.set.success",
      single: fn holder, _ -> [shown, ScoreHolders.feedback(holder), value] end,
      multiple: &[shown, &1, value]
    )
  end

  defp players(
         action,
         _,
         %{"targets" => targets, "objective" => name, "score" => amount},
         source
       )
       when action in ["add", "remove"] do
    holders = ScoreHolders.all(source, targets)
    objective = writable!(name)
    values = run!(:add_scores, [holders, name, if(action == "add", do: amount, else: -amount)])
    shown = Names.objective(objective)

    Feedback.tracked(
      source,
      Enum.zip(holders, values),
      "commands.scoreboard.players.#{action}.success",
      count: :any,
      single: &[amount, shown, ScoreHolders.feedback(&1), &2],
      multiple: &[amount, shown, &1]
    )
  end

  defp players("reset", _, %{"targets" => targets} = arguments, source) do
    holders = ScoreHolders.all(source, targets)
    names = Enum.map(holders, & &1.name)

    case arguments["objective"] do
      nil ->
        Board.run(:reset, [names])

        Feedback.tracked(
          source,
          Enum.map(holders, &{&1, 1}),
          "commands.scoreboard.players.reset.all",
          single: fn holder, _ -> [ScoreHolders.feedback(holder)] end,
          multiple: &[&1]
        )

      name ->
        shown = Names.objective(objective!(name))
        Board.run(:reset, [names, name])

        Feedback.tracked(
          source,
          Enum.map(holders, &{&1, 1}),
          "commands.scoreboard.players.reset.specific",
          single: fn holder, _ -> [shown, ScoreHolders.feedback(holder)] end,
          multiple: &[shown, &1]
        )
    end
  end

  defp players("enable", _, %{"targets" => targets, "objective" => name}, source) do
    holders = ScoreHolders.all(source, targets)
    objective = objective!(name)

    if objective.criteria != "trigger",
      do: Error.fail!("commands.scoreboard.players.enable.invalid")

    changed = run!(:enable_trigger, [holders, name])
    shown = Names.objective(objective)

    Feedback.tracked(
      source,
      for({holder, true} <- Enum.zip(holders, changed), do: {holder, 1}),
      "commands.scoreboard.players.enable.success",
      zero: "commands.scoreboard.players.enable.failed",
      single: fn holder, _ -> [shown, ScoreHolders.feedback(holder)] end,
      multiple: &[shown, &1]
    )
  end

  defp players("display", [what | rest], %{"targets" => targets, "objective" => name} = a, source) do
    holders = ScoreHolders.all(source, targets)
    shown = Names.objective(objective!(name))
    done = Enum.map(holders, &{&1, 1})
    key = "commands.scoreboard.players.display."

    case {what, a["name"]} do
      {"name", nil} ->
        run!(:set_score_display, [holders, name, nil])

        Feedback.tracked(source, done, key <> "name.clear.success",
          single: fn holder, _ -> [ScoreHolders.feedback(holder), shown] end,
          multiple: &[&1, shown]
        )

      {"name", display} ->
        display = ComponentResolver.resolve(display, source)
        run!(:set_score_display, [holders, name, display])

        Feedback.tracked(source, done, key <> "name.set.success",
          single: fn holder, _ -> [display, ScoreHolders.feedback(holder), shown] end,
          multiple: &[display, &1, shown]
        )

      {"numberformat", _} ->
        format = number_format(rest, a, source)
        run!(:set_score_format, [holders, name, format])
        key = key <> "numberFormat.#{if format, do: "set", else: "clear"}.success"

        Feedback.tracked(source, done, key,
          single: fn holder, _ -> [ScoreHolders.feedback(holder), shown] end,
          multiple: &[&1, shown]
        )
    end
  end

  defp players("operation", _, arguments, source) do
    targets = ScoreHolders.all(source, arguments["targets"])
    name = arguments["targetObjective"]
    objective = writable!(name)
    sources = ScoreHolders.all(source, arguments["source"])
    from = objective!(arguments["sourceObjective"]).name

    values =
      case Board.run(:operate, [targets, name, arguments["operation"], sources, from]) do
        {:error, :div0} -> Error.fail!("arguments.operation.div0")
        result -> result!(result, name)
      end

    shown = Names.objective(objective)

    Feedback.tracked(
      source,
      Enum.zip(targets, values),
      "commands.scoreboard.players.operation.success",
      count: :any,
      single: &[shown, ScoreHolders.feedback(&1), &2],
      multiple: &[shown, &1]
    )
  end

  # ---- trigger ----

  @doc "`/trigger <objective> [add|set <value>]`: a player on its own unlocked trigger."
  def trigger(%{"objective" => name, literals: literals} = arguments, source) do
    player = Source.player!(source)
    objective = objective!(name)
    if objective.criteria != "trigger", do: Error.fail!("commands.trigger.failed.invalid")
    value = arguments["value"]

    {change, key, args} =
      case literals do
        [] -> {{:add, 1}, "simple", []}
        ["add"] -> {{:add, value}, "add", [value]}
        ["set"] -> {{:set, value}, "set", [value]}
      end

    case Board.run(:trigger, [ScoreHolders.holder(player), name, change]) do
      {:error, :unprimed} ->
        Error.fail!("commands.trigger.failed.unprimed")

      result ->
        value = result!(result, name)
        say(source, "commands.trigger.#{key}.success", [Names.objective(objective) | args])
        value
    end
  end

  @doc "The triggers `/scoreboard players enable` can unlock, and those `/trigger` can use."
  def suggest(["trigger" | _], _arguments, %{player: nil}), do: {:names, []}

  def suggest(["trigger" | _], _arguments, source) do
    scores = Board.scores(source.player.name) || %{}
    {:names, for(name <- triggers(), match?(%{^name => %{locked: false}}, scores), do: name)}
  end

  def suggest(["scoreboard", "players", "enable" | _], %{"targets" => targets}, source) do
    holders = ScoreHolders.all(source, targets)

    {:names,
     for(
       name <- triggers(),
       Enum.any?(holders, &(not match?(%{locked: false}, Board.score(&1.name, name)))),
       do: name
     )}
  catch
    {:command_syntax, _} -> {:names, []}
  end

  def suggest(_path, _arguments, _source), do: {:names, []}

  defp triggers, do: for(o <- Board.objectives(), o.criteria == "trigger", do: o.name)

  # ---- shared ----

  @doc "The objective `name`, or `arguments.objective.notFound`."
  def objective!(name),
    do: Board.objective(name) || Error.fail!("arguments.objective.notFound", [name])

  defp writable!(name) do
    objective = objective!(name)

    if Criteria.read_only?(objective.criteria),
      do: Error.fail!("arguments.objective.readonly", [name]),
      else: objective
  end

  defp run!(operation, [name | _] = arguments) when is_binary(name),
    do: operation |> Board.run(arguments) |> result!(name)

  defp run!(:display_objective, [_slot, name] = arguments),
    do: :display_objective |> Board.run(arguments) |> result!(name)

  defp run!(operation, [_holders, name | _] = arguments),
    do: operation |> Board.run(arguments) |> result!(name)

  defp result!({:ok, value}, _name), do: value

  defp result!({:error, :duplicate}, _name),
    do: Error.fail!("commands.scoreboard.objectives.add.duplicate")

  # Removed by another command since this one looked.
  defp result!({:error, :no_objective}, name),
    do: Error.fail!("arguments.objective.notFound", [name])

  defp say(source, key, args, broadcast \\ true),
    do: Feedback.success(source, Text.translatable(key, args), broadcast)
end
