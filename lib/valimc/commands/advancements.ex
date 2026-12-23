defmodule Valimc.Commands.Advancements do
  @moduledoc """
  `/advancement` (VMC-052c), vanilla's `AdvancementCommands`: `grant` or
  `revoke` for players one advancement, one criterion of it, what leads to
  it, what follows it, both, or everything.
  """
  alias Valimc.Commands.{Feedback, Remote, Source, Targets}
  alias Valimc.Player.Advancements.Facts
  alias Valimc.Text
  alias Valimc.Text.Error

  @doc "The criteria of the advancement named, for the one argument the client asks for."
  def suggest(_path, %{"advancement" => id}, _source) do
    case Facts.get(id) do
      nil -> {:names, []}
      advancement -> {:names, advancement.criteria}
    end
  end

  def suggest(_path, _arguments, _source), do: {:names, []}

  def advancement(%{"targets" => targets, literals: [action, mode]} = arguments, source) do
    players = Targets.required_players(source, targets)

    case {mode, arguments} do
      {"everything", _} ->
        perform(source, players, action, :all, length(Facts.ids()))

      {"only", %{"criterion" => criterion}} ->
        one = advancement!(arguments)

        if criterion not in one.criteria,
          do: Error.fail!("commands.advancement.criterionNotFound", [one.name, criterion])

        players
        |> run({action, [one.id], criterion})
        |> report(source, "#{action}.criterion", [criterion, one.name])

      _ ->
        one = advancement!(arguments)
        before = if mode in ["until", "through"], do: Facts.ancestors(one.id), else: []
        below = if mode in ["from", "through"], do: Facts.descendants(one.id), else: []
        ids = before ++ [one.id] ++ below
        perform(source, players, action, ids, if(ids == [one.id], do: one, else: length(ids)))
    end
  end

  defp advancement!(%{"advancement" => id}),
    do: Facts.get(id) || Error.fail!("advancement.advancementNotFound", [id])

  defp perform(source, players, action, ids, subject) do
    {number, argument} =
      if is_integer(subject), do: {"many", subject}, else: {"one", subject.name}

    players |> run({action, ids, nil}) |> report(source, "#{action}.#{number}", [argument])
  end

  # `[{player, how many it changed}]`.
  defp run(players, {action, ids, criterion}) do
    op = {:advancements, String.to_existing_atom(action), ids, criterion}

    for {player, count} <- Remote.run_all!(players, fn _ -> op end),
        do: {player, if(is_integer(count), do: count, else: 0)}
  end

  # `CommandResponseTracker`: success names the players something changed for,
  # failure all of them.
  defp report(tracked, source, key, arguments) do
    changed = Enum.reject(tracked, &(elem(&1, 1) == 0))
    key = "commands.advancement.#{key}.to."

    if changed == [] do
      {suffix, players} = players(tracked)
      Error.fail!(key <> suffix <> ".failure", arguments ++ [players])
    else
      {suffix, players} = players(changed)

      Feedback.success(
        source,
        Text.translatable(key <> suffix <> ".success", arguments ++ [players])
      )

      changed |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    end
  end

  defp players([{player, _}]), do: {"one", Source.display_name(player)}
  defp players(many), do: {"many", length(many)}
end
