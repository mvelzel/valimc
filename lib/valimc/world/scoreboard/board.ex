defmodule Valimc.World.Scoreboard.Board do
  @moduledoc """
  The world's scoreboard as a value (VMC-052b), vanilla's `Scoreboard` and
  `ServerScoreboard`. Every operation returns `{result, board}`; the board
  gathers the packets vanilla broadcasts (`out`, newest first) and the rows
  that changed (`touched`), which its owner takes with `take/1`.

  - `objectives`: `%{name, criteria, display, render, auto, format}` by name;
  - `scores`: `%{objective name => %{value, locked, display, format}}` by
    holder name;
  - `display`: the objective's name by display slot; clients know only the
    objectives shown in one ("tracked");
  - `teams` by name, and `members`: the team's name by member name.

  A number format is nil, `:blank`, `{:styled, style fields}` or `{:fixed,
  component}`. Holders are those of `Scoreboard.Names`.
  """
  alias Valimc.Text
  alias Valimc.World.Scoreboard.{Criteria, Names, Packets}

  defstruct objectives: %{},
            scores: %{},
            display: %{},
            teams: %{},
            members: %{},
            out: [],
            touched: MapSet.new()

  @doc "`{packets, changed keys, board}`: what gathered since the last take."
  def take(board),
    do: {Enum.reverse(board.out), board.touched, %{board | out: [], touched: MapSet.new()}}

  @doc "The packets a joining player gets (`PlayerList.updateEntireScoreboard`)."
  def join_packets(board) do
    members = Enum.group_by(board.members, &elem(&1, 1), &elem(&1, 0))

    teams =
      for {name, team} <- Enum.sort(board.teams),
          do: Packets.team_added(team, Map.get(members, name, []))

    shown =
      Packets.slots() |> Enum.map(&board.display[&1]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    teams ++ Enum.flat_map(shown, &tracking_packets(board, &1))
  end

  # ---- objectives ----

  def add_objective(board, name, criteria, display) do
    if is_map_key(board.objectives, name) do
      {{:error, :duplicate}, board}
    else
      objective = %{
        name: name,
        criteria: criteria,
        display: display,
        render: Criteria.render(criteria),
        auto: false,
        format: nil
      }

      {{:ok, objective}, put_objective(board, objective)}
    end
  end

  def remove_objective(board, name) do
    with_objective(board, name, fn objective ->
      board = %{board | objectives: Map.delete(board.objectives, name)}

      board =
        for slot <- Packets.slots(), board.display[slot] == name, reduce: board do
          board -> show(board, slot, nil)
        end

      board =
        for {holder, %{^name => _} = scores} <- board.scores, reduce: board do
          board -> put_scores(board, holder, Map.delete(scores, name))
        end

      {{:ok, objective}, touch(board, {:objective, name})}
    end)
  end

  @doc "Set `key` (`display`, `render`, `auto` or `format`) of an objective."
  def modify_objective(board, name, key, value) do
    with_objective(board, name, fn objective ->
      objective = Map.replace!(objective, key, value)
      board = put_objective(board, objective)

      board =
        if tracked?(board, name),
          do: emit(board, Packets.objective_changed(objective)),
          else: board

      {{:ok, objective}, board}
    end)
  end

  @doc "Show the objective `name` in `slot`, or nothing (nil)."
  def display_objective(board, slot, nil), do: {:ok, show(board, slot, nil)}

  def display_objective(board, slot, name),
    do: with_objective(board, name, &{{:ok, &1}, show(board, slot, name)})

  defp show(board, slot, name) do
    old = board.display[slot]
    known = name != nil and tracked?(board, name)

    display =
      if name, do: Map.put(board.display, slot, name), else: Map.delete(board.display, slot)

    board = touch(%{board | display: display}, {:display, slot})

    board =
      cond do
        old in [nil, name] -> board
        tracked?(board, old) -> emit(board, Packets.display(slot, name))
        true -> emit(board, Packets.objective_removed(old))
      end

    cond do
      name == nil -> board
      known -> emit(board, Packets.display(slot, name))
      true -> Enum.reduce(tracking_packets(board, name), board, &emit(&2, &1))
    end
  end

  defp tracked?(board, name), do: Enum.any?(board.display, &(elem(&1, 1) == name))

  # `getStartTrackingPackets`.
  defp tracking_packets(board, name) do
    slots = for slot <- Packets.slots(), board.display[slot] == name, do: slot
    scores = for {holder, %{^name => score}} <- board.scores, do: {holder, score}

    [Packets.objective_added(board.objectives[name])] ++
      Enum.map(slots, &Packets.display(&1, name)) ++
      for({holder, score} <- Enum.sort(scores), do: Packets.score(holder, name, score))
  end

  # ---- scores ----

  def set_scores(board, holders, name, value),
    do: each_score(board, holders, name, &set(&1, &2, value))

  def add_scores(board, holders, name, amount) do
    each_score(board, holders, name, fn board, access ->
      set(board, access, value(board, access) + amount)
    end)
  end

  @doc """
  `/scoreboard players operation`: `operation` (`"+="`, `"><"`, ...) of every
  source on every target. A division by zero (`{:error, :div0}`) leaves what
  the earlier ones changed.
  """
  def operate(board, targets, target_name, operation, sources, source_name) do
    with_objective(board, target_name, fn _ ->
      with_objective(board, source_name, fn _ ->
        operate_all(board, targets, target_name, operation, sources, source_name)
      end)
    end)
  end

  defp operate_all(board, targets, target_name, operation, sources, source_name) do
    pairs =
      for target <- targets, {source, i} <- Enum.with_index(sources), do: {target, source, i}

    pairs
    |> Enum.reduce_while({board, nil}, fn {target, source, index}, {board, access} ->
      {access, board} = if index == 0, do: open(board, target, target_name), else: {access, board}
      {from, board} = open(board, source, source_name)
      a = value(board, access)
      b = value(board, from)

      case operation(operation, a, b) do
        :swap ->
          {access, board} = set(board, access, b)
          {_from, board} = set(board, from, a)
          {:cont, {board, access}}

        {:error, reason} ->
          {:halt, {{:error, reason}, board}}

        value ->
          {access, board} = set(board, access, value)
          {:cont, {board, access}}
      end
    end)
    |> case do
      {{:error, _} = error, board} ->
        {error, board}

      {board, _access} ->
        {{:ok, Enum.map(targets, &board.scores[&1.name][target_name].value)}, board}
    end
  end

  # `OperationArgument`.
  defp operation("=", _a, b), do: b
  defp operation("+=", a, b), do: a + b
  defp operation("-=", a, b), do: a - b
  defp operation("*=", a, b), do: a * b
  defp operation(divide, _a, 0) when divide in ["/=", "%="], do: {:error, :div0}
  defp operation("/=", a, b), do: Integer.floor_div(a, b)
  defp operation("%=", a, b), do: Integer.mod(a, b)
  defp operation("<", a, b), do: min(a, b)
  defp operation(">", a, b), do: max(a, b)
  defp operation("><", _a, _b), do: :swap

  @doc "Unlock a trigger for `holders`: whether each was locked."
  def enable_trigger(board, holders, name) do
    with_objective(board, name, fn _ ->
      {changed, board} =
        Enum.map_reduce(holders, board, fn holder, board ->
          {access, board} = open(board, holder, name)

          if score(board, access).locked,
            do: {true, lock(board, access, false)},
            else: {false, board}
        end)

      {{:ok, changed}, board}
    end)
  end

  @doc "`/trigger`: `{:add, n}` or `{:set, n}` on an unlocked trigger, which locks it."
  def trigger(board, holder, name, change) do
    with_objective(board, name, fn _ ->
      case board.scores[holder.name] do
        %{^name => %{locked: false} = score} ->
          {access, board} = open(board, holder, name)
          board = lock(board, access, true)

          value =
            case change do
              {:add, amount} -> score.value + amount
              {:set, value} -> value
            end

          {access, board} = set(board, access, value)
          {{:ok, value(board, access)}, board}

        _ ->
          {{:error, :unprimed}, board}
      end
    end)
  end

  def set_score_display(board, holders, name, display) do
    each_score(board, holders, name, fn board, access ->
      score = score(board, access)

      if access.sync or score.display != display,
        do: write(board, access, %{score | display: display}),
        else: {access, board}
    end)
  end

  def set_score_format(board, holders, name, format) do
    each_score(board, holders, name, fn board, access ->
      write(board, access, %{score(board, access) | format: format})
    end)
  end

  @doc "`resetAllPlayerScores` of holder names."
  def reset(board, names), do: {:ok, Enum.reduce(names, board, &forget(&2, &1))}

  @doc "`resetSinglePlayerScore` of holder names."
  def reset(board, names, name) do
    board =
      Enum.reduce(names, board, fn holder, board ->
        case board.scores[holder] do
          nil ->
            board

          scores ->
            left = Map.delete(scores, name)

            cond do
              left == %{} ->
                forget(board, holder)

              left == scores ->
                board

              true ->
                board = put_scores(board, holder, left)

                if tracked?(board, name),
                  do: emit(board, Packets.score_reset(holder, name)),
                  else: board
            end
        end
      end)

    {:ok, board}
  end

  defp forget(board, holder) do
    if is_map_key(board.scores, holder) do
      board =
        touch(%{board | scores: Map.delete(board.scores, holder)}, {:score, holder})

      if board.display == %{}, do: board, else: emit(board, Packets.score_reset(holder, nil))
    else
      board
    end
  end

  # ---- play ----

  @doc """
  Changes from play (`Scoreboard.Feed`): `{:add | :set, criterion, holder,
  number}` on every objective of the criterion (`forAllObjectives`), and
  `{:removed, holder name}` for an entity that is gone (`entityRemoved`).
  """
  def play(board, changes) do
    objectives = Enum.group_by(Map.values(board.objectives), & &1.criteria, & &1.name)

    board =
      Enum.reduce(changes, board, fn
        {:removed, name}, board ->
          board |> forget(name) |> leave_team(name) |> elem(1)

        {op, criterion, holder, number}, board ->
          for name <- Map.get(objectives, criterion, []), reduce: board do
            board ->
              {access, board} = open(board, holder, name)
              number = if op == :add, do: value(board, access) + number, else: number
              board |> set(access, number) |> elem(1)
          end
      end)

    {:ok, board}
  end

  # A score as vanilla's `ScoreAccess`: `sync` while a score it created was
  # not sent yet.
  defp open(board, holder, name) do
    scores = Map.get(board.scores, holder.name, %{})
    new = not is_map_key(scores, name)

    board =
      if new,
        do:
          put_scores(
            board,
            holder.name,
            Map.put(scores, name, %{value: 0, locked: true, display: nil, format: nil})
          ),
        else: board

    {%{holder: holder, objective: name, sync: new}, board}
  end

  defp score(board, access), do: board.scores[access.holder.name][access.objective]
  defp value(board, access), do: score(board, access).value

  defp set(board, access, value) do
    old = score(board, access)
    new = %{old | value: int(value)}

    new =
      with true <- board.objectives[access.objective].auto,
           display when display != nil <-
             Names.display(access.holder, team_of(board, access.holder.name)) do
        %{new | display: display}
      else
        _ -> new
      end

    if access.sync or new != old, do: write(board, access, new), else: {access, board}
  end

  defp lock(board, access, locked) do
    score = %{score(board, access) | locked: locked}

    if access.sync,
      do: board |> write(access, score) |> elem(1),
      else: store(board, access, score)
  end

  # Store and send a score (`onScoreChanged`).
  defp write(board, access, score) do
    %{holder: %{name: holder}, objective: name} = access
    board = store(board, access, score)

    board =
      if tracked?(board, name),
        do: emit(board, Packets.score(holder, name, score)),
        else: board

    {%{access | sync: false}, board}
  end

  defp store(board, %{holder: %{name: holder}, objective: name}, score),
    do: put_scores(board, holder, Map.put(board.scores[holder], name, score))

  defp each_score(board, holders, name, change) do
    with_objective(board, name, fn _ ->
      {values, board} =
        Enum.map_reduce(holders, board, fn holder, board ->
          {access, board} = open(board, holder, name)
          {access, board} = change.(board, access)
          {value(board, access), board}
        end)

      {{:ok, values}, board}
    end)
  end

  # Java's int arithmetic.
  defp int(value) do
    <<value::signed-32>> = <<value::32>>
    value
  end

  # ---- teams ----

  def add_team(board, name, display) do
    if is_map_key(board.teams, name) do
      {{:error, :duplicate}, board}
    else
      team = new_team(name)
      board = board |> put_team(team) |> emit(Packets.team_added(team, []))
      modify_team(board, name, :display, display)
    end
  end

  @doc "A team as vanilla makes it."
  def new_team(name) do
    %{
      name: name,
      display: Text.literal(name),
      prefix: Text.empty(),
      suffix: Text.empty(),
      color: nil,
      friendly_fire: true,
      see_invisible: true,
      nametag: :always,
      death: :always,
      collision: :always
    }
  end

  def modify_team(board, name, key, value) do
    with_team(board, name, fn team ->
      team = Map.replace!(team, key, value)
      {{:ok, team}, board |> put_team(team) |> emit(Packets.team_changed(team))}
    end)
  end

  def remove_team(board, name) do
    with_team(board, name, fn team ->
      members = team_members(board, name)

      board = %{
        board
        | teams: Map.delete(board.teams, name),
          members: Map.drop(board.members, members)
      }

      board = Enum.reduce(members, touch(board, {:team, name}), &touch(&2, {:member, &1}))
      {{:ok, team}, emit(board, Packets.team_removed(name))}
    end)
  end

  def join_team(board, name, members) do
    with_team(board, name, fn team ->
      {{:ok, team}, Enum.reduce(members, board, &join(&2, &1, name))}
    end)
  end

  defp join(board, member, name) do
    {_, board} = leave_team(board, member)

    %{board | members: Map.put(board.members, member, name)}
    |> touch({:member, member})
    |> emit(Packets.team_joined(name, member))
  end

  @doc "Take `members` off their teams: whether each was on one."
  def leave_teams(board, members), do: Enum.map_reduce(members, board, &leave_team(&2, &1))

  @doc "Take every member off a team: how many it had."
  def empty_team(board, name) do
    with_team(board, name, fn _ ->
      members = team_members(board, name)
      {_, board} = leave_teams(board, members)
      {{:ok, length(members)}, board}
    end)
  end

  defp leave_team(board, member) do
    case Map.pop(board.members, member) do
      {nil, _} ->
        {false, board}

      {name, members} ->
        {true,
         %{board | members: members}
         |> touch({:member, member})
         |> emit(Packets.team_left(name, member))}
    end
  end

  @doc """
  Membership from play: `{member, team}` joins an existing team (a summoned
  or converted mob, an entity's saved `Team`), nil leaves.
  """
  def place(board, pairs) do
    board =
      Enum.reduce(pairs, board, fn
        {member, name}, board when is_map_key(board.teams, name) -> join(board, member, name)
        {_member, _missing}, board -> board
      end)

    {:ok, board}
  end

  defp team_members(board, name),
    do: for({member, ^name} <- board.members, do: member) |> Enum.sort()

  defp team_of(board, member), do: board.teams[board.members[member]]

  # ---- rows ----

  defp with_objective(board, name, fun) do
    case board.objectives[name] do
      nil -> {{:error, :no_objective}, board}
      objective -> fun.(objective)
    end
  end

  defp with_team(board, name, fun) do
    case board.teams[name] do
      nil -> {{:error, :no_team}, board}
      team -> fun.(team)
    end
  end

  defp put_objective(board, objective),
    do:
      touch(
        %{board | objectives: Map.put(board.objectives, objective.name, objective)},
        {:objective, objective.name}
      )

  defp put_team(board, team),
    do: touch(%{board | teams: Map.put(board.teams, team.name, team)}, {:team, team.name})

  defp put_scores(board, holder, scores),
    do: touch(%{board | scores: Map.put(board.scores, holder, scores)}, {:score, holder})

  defp touch(board, key), do: %{board | touched: MapSet.put(board.touched, key)}
  defp emit(board, packet), do: %{board | out: [packet | board.out]}
end
