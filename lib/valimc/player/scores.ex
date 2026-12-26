defmodule Valimc.Player.Scores do
  @moduledoc """
  What a player's session tells the scoreboard (VMC-052b), and what its team
  means for its death message.

  The read-only criteria follow the values a tick changed
  (`ServerPlayer.doTick`), whether or not an objective counts them yet: as in
  vanilla, a new objective shows a player once its value changes. A death
  counts for the player and for whoever its kill is credited to
  (`getKillCredit`): the last player that hurt it within 100 ticks, else the
  last living entity.
  """
  alias Valimc.Living.{Armor, DamageSource}
  alias Valimc.Data.EntityTypes
  alias Valimc.Player.{Advancements, PlayerList, Statistics}
  alias Valimc.Protocol.ServerText
  alias Valimc.Text
  alias Valimc.World.{GameTick, Scoreboard}
  alias Valimc.World.Scoreboard.{Feed, Names}

  @memory 100
  @armor 5..8

  @doc "The player's score holder."
  def holder(%{name: name, uuid: uuid}), do: Names.player_holder(name, uuid)

  @doc "The player's name as its team dresses it."
  def name(%{name: name, uuid: uuid}), do: Names.player(name, uuid)

  @doc "The read-only criteria whose values changed since the last tick."
  def tick(%{player: player} = state) do
    old = Map.get(state, :recorded) || %{worn: nil, values: %{}}
    own = Map.take(Valimc.Living.attributes(player.living), ["minecraft:armor"])
    worn = {own, for(slot <- @armor, do: Valimc.Menus.Inventory.get(state.inventory, slot))}

    armor =
      if worn == old.worn,
        do: old.values["armor"],
        else: Armor.attributes(Armor.equipment(state.inventory), own).armor

    %{living: living, progression: %{experience: experience}} = player

    values = %{
      "health" => ceil(living.health.value + living.absorption),
      "food" => player.food.level,
      "air" => living.air_supply,
      "armor" => armor,
      "xp" => experience.total,
      "level" => experience.level
    }

    if values == old.values do
      state
    else
      for {criterion, value} <- values,
          old.values[criterion] != value,
          do: Feed.set(criterion, holder(player), value)

      Map.put(state, :recorded, %{worn: worn, values: values})
    end
  end

  @doc "`living` hurt by `attacker` (a living entity, or nil), which gets the credit if it dies."
  def struck(living, nil, _source), do: living

  def struck(living, attacker, source) do
    now = GameTick.current()

    living =
      if DamageSource.is?(source, :no_anger),
        do: living,
        else: %{living | hurt_by: {attacker, now}}

    if attacker.player, do: %{living | hurt_by_player: {attacker, now}}, else: living
  end

  @doc "`getKillCredit`: the attacker a death of `living` counts for, or nil."
  def credit(living) do
    now = GameTick.current()

    case living do
      %{hurt_by_player: {attacker, at}} when now - at < @memory -> attacker
      %{hurt_by: {attacker, at}} when now - at <= @memory -> attacker
      _ -> nil
    end
  end

  @doc "The player died: its death, and the kill of a player it is credited to, count."
  def died(%{player: %{uuid: uuid} = player} = state) do
    Feed.add("deathCount", holder(player))
    Statistics.award(uuid, :deaths)
    Statistics.reset(uuid, :time_since_death)
    Statistics.reset(uuid, :time_since_rest)

    credit = credit(player.living)
    if credit, do: Statistics.award(uuid, {:killed_by, EntityTypes.id(credit.type)})
    Advancements.Events.player_killed(uuid, credit, Advancements.Checks.player(state))

    case credit do
      %{player: true, uuid: killer} when killer != uuid ->
        Statistics.award(killer, :player_kills)
        Feed.kill(killer, holder(player), :player)

      _ ->
        :ok
    end
  end

  @doc """
  Tell the players the death message their teams let them see
  (`Team.getDeathMessageVisibility`).
  """
  def announce(player, message) do
    event = {:chat, message}

    case Scoreboard.team_of(player.name) do
      %{death: rule} = team when rule != :always ->
        for other <- PlayerList.all(), shown?(rule, team, player, other) do
          PlayerList.deliver(other.pid, event)
        end

        :ok

      _ ->
        require Logger
        Logger.info(Text.Render.string(tag(message)))
        PlayerList.broadcast(event)
    end
  end

  defp shown?(:never, _team, _player, _other), do: false

  defp shown?(rule, %{name: name}, player, other) do
    same = match?(%{name: ^name}, Scoreboard.team_of(other.name))

    case rule do
      :hide_for_other_teams -> same and other.uuid != player.uuid
      :hide_for_own_team -> not same
    end
  end

  defp tag(%ServerText{tag: tag}), do: tag
  defp tag(tag), do: tag
end
