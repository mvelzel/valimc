defmodule Valimc.World.Scoreboard.Feed do
  @moduledoc """
  What play does to the scoreboard (VMC-052b), gathered in the process it
  happens in: a group, which flushes at the end of its tick.

  Changes to one holder's criterion fold into one: `add/3` sums, `set/3`
  keeps the last. Nothing is gathered for a criterion no objective has, nor
  for an entity the board does not know. A batch goes to the owner as one
  cast, and the next one only once the owner has applied it, so a group has
  at most one message in the owner's mailbox and its gathered changes are
  bounded by its players' criteria.
  """
  alias Valimc.World.Scoreboard
  alias Valimc.World.Scoreboard.{Allies, Names}

  @key __MODULE__
  @empty %{changes: %{}, removed: [], places: %{}, gate: nil}

  @doc "Add `amount` to the scores of `holder` in the objectives of `criterion`."
  def add(criterion, holder, amount \\ 1), do: change(:add, criterion, holder, amount)

  @doc "Set the scores of `holder` in the objectives of `criterion`."
  def set(criterion, holder, value), do: change(:set, criterion, holder, value)

  defp change(op, criterion, holder, number) do
    if Scoreboard.counts?(criterion) do
      update(fn feed ->
        changes =
          Map.update(
            feed.changes,
            {criterion, holder.name},
            {op, criterion, holder, number},
            fn
              {old_op, _, _, old} when op == :add -> {old_op, criterion, holder, old + number}
              _ -> {:set, criterion, holder, number}
            end
          )

        %{feed | changes: changes}
      end)
    end

    :ok
  end

  @doc "A dead or removed entity's scores and team go (`Scoreboard.entityRemoved`)."
  def removed(uuid) do
    if Scoreboard.used?() or match?(%{places: places} when places != %{}, Process.get(@key)),
      do: forget(uuid),
      else: :ok
  end

  defp forget(uuid) do
    name = Valimc.Data.UUID.to_string(uuid)

    case Process.get(@key) do
      %{places: %{^name => _}} -> update(&%{&1 | places: Map.delete(&1.places, name)})
      _ -> :ok
    end

    if Scoreboard.knows?(name), do: update(&%{&1 | removed: [{:removed, name} | &1.removed]})

    :ok
  end

  @doc "The entity `uuid` joins the team named `team` (nil: nothing happens)."
  def join(_uuid, nil), do: :ok

  def join(uuid, team) do
    name = Valimc.Data.UUID.to_string(uuid)
    update(&%{&1 | places: Map.put(&1.places, name, team)})
    :ok
  end

  @doc "The entity `uuid`, made from `parent`, joins its parent's team."
  def inherit(uuid, parent) do
    case Allies.team(parent) do
      nil -> :ok
      %{name: team} -> join(uuid, team)
    end
  end

  @doc """
  A kill counts for the player `killer` (`ServerPlayer.awardKillScore`):
  `victim` is its score holder, `kind` whether it was a `:player` or `:mob`.
  """
  def kill(killer, victim, kind) do
    if Scoreboard.counting?() do
      with %{name: name, uuid: uuid} when name != victim.name <- Allies.player(killer) do
        holder = Names.player_holder(name, uuid)
        add("totalKillCount", holder)
        if kind == :player, do: add("playerKillCount", holder)
        team_kill("teamkill", holder, victim)
        team_kill("killedByTeam", victim, holder)
      end
    end

    :ok
  end

  # `handleTeamKill`: a score of `holder` for the colour of the other's team.
  defp team_kill(criterion, holder, other) do
    case Scoreboard.team_of(other.name) do
      %{color: color} when color != nil -> add("#{criterion}.#{color}", holder)
      _ -> :ok
    end
  end

  @doc "Send what gathered, unless the owner still has this process's last batch."
  def flush do
    case Process.get(@key) do
      nil ->
        :ok

      %{changes: changes, removed: [], places: places} when changes == %{} and places == %{} ->
        :ok

      feed ->
        gate = gate(feed.gate)

        if :atomics.compare_exchange(elem(gate, 1), 1, 0, 1) == :ok do
          Scoreboard.play(
            Map.values(feed.changes) ++ feed.removed,
            Map.to_list(feed.places),
            elem(gate, 1)
          )

          Process.put(@key, %{@empty | gate: gate})
        end

        :ok
    end
  end

  # A restarted owner never clears the gate of the batch it lost.
  defp gate(gate) do
    owner = Process.whereis(Scoreboard)

    case gate do
      {^owner, _} -> gate
      _ -> {owner, :atomics.new(1, [])}
    end
  end

  defp update(fun), do: Process.put(@key, fun.(Process.get(@key) || @empty))
end
