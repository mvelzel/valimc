defmodule Valimc.Player.Warnings do
  @moduledoc """
  How often sculk shriekers warned a player of the warden (VMC-051e,
  `WardenSpawnTracker`): `%{level:, since:, cooldown:}`, the level 0..4, the
  ticks since the last warning and those until the next may come. The player
  keeps it through death and in its file; it ticks with the player.
  """
  @most 4
  @cooldown 200
  @fades 12_000
  @none %{level: 0, since: 0, cooldown: 0}

  @doc "A player no shrieker warned."
  def none, do: @none

  @doc "The player's warnings."
  def of(player), do: Map.get(player, :warnings) || @none

  def put(player, warnings), do: Map.put(player, :warnings, warnings)

  @doc "One tick of the session's player. Without a warning there is nothing to fade."
  def tick(%{player: %{warnings: %{level: 0, cooldown: 0}}} = state), do: state

  def tick(%{player: %{warnings: %{} = warnings} = player} = state),
    do: %{state | player: %{player | warnings: ticked(warnings)}}

  def tick(state), do: state

  @doc "`WardenSpawnTracker.tick`."
  def ticked(%{level: level, since: since, cooldown: cooldown}) do
    cooldown = max(cooldown - 1, 0)

    if since >= @fades,
      do: %{level: max(level - 1, 0), since: 0, cooldown: cooldown},
      else: %{level: level, since: since + 1, cooldown: cooldown}
  end

  @doc """
  One more warning of the players with `warnings`, who all then share it: nil
  while one of them was warned too recently (`WardenSpawnTracker.tryWarn`).
  """
  def warn([_ | _] = warnings) do
    unless Enum.any?(warnings, &(&1.cooldown > 0)) do
      highest = Enum.max_by(warnings, & &1.level)
      %{level: min(highest.level + 1, @most), since: 0, cooldown: @cooldown}
    end
  end

  @doc "Whether a player's file may hold `warnings`."
  def valid?(%{level: level, since: since, cooldown: cooldown} = warnings),
    do:
      map_size(warnings) == 3 and level in 0..@most and is_integer(since) and since >= 0 and
        is_integer(cooldown) and cooldown >= 0

  def valid?(_), do: false
end
