defmodule Valimc.World.Scoreboard.Allies do
  @moduledoc """
  What teams mean between entities in play (VMC-052b): who are allies
  (`Entity.isAlliedTo`) and whom a member may hurt
  (`Entity.doTeamsAllowDamage`), read from the published scoreboard. An entity
  is its uuid: a player's team is kept under its name, any other's under the
  uuid. A world without teams answers from one number.

  Mobs read the same facts natively: `native/1` is what a group hands them.
  """
  alias Valimc.Player.PlayerList
  alias Valimc.World.Scoreboard

  @doc "The team of the entity `uuid`, or nil."
  def team(uuid) do
    if Scoreboard.teams_version() != 0, do: Scoreboard.team_of(member(uuid))
  end

  @doc "Whether two entities are on one team."
  def allied?(a, b) do
    case team(a) do
      nil -> false
      %{name: name} -> match?(%{name: ^name}, team(b))
    end
  end

  @doc "Whether their teams let one hurt the other."
  def allow_damage?(a, b) do
    case team(a) do
      nil -> true
      %{friendly_fire: true} -> true
      %{name: name} -> not match?(%{name: ^name}, team(b))
    end
  end

  @doc "Whether the player `a` may hurt the player `b` (`ServerPlayer.canHarmPlayer`)."
  def harmable?(a, b),
    do: Valimc.World.GameRules.get(:pvp) and allow_damage?(a, b)

  @doc """
  The teams for `Native.mob_world_set/2`, with the `players` (uuids) near its
  mobs: `{[{name, collision, friendly_fire}], [{uuid, index}]}`.
  """
  def native(players) do
    teams = Scoreboard.teams()
    index = teams |> Enum.with_index() |> Map.new(fn {team, i} -> {team.name, i} end)

    mobs =
      for {member, team} <- Scoreboard.memberships(),
          {:ok, uuid} <- [Valimc.Data.UUID.parse(member)],
          do: {uuid, index[team]}

    players =
      for uuid <- players, %{name: name} <- [team(uuid)], do: {uuid, index[name]}

    {for(team <- teams, do: {team.name, team.collision, team.friendly_fire}), mobs ++ players}
  end

  defp member(uuid) do
    case player(uuid) do
      nil -> Valimc.Data.UUID.to_string(uuid)
      %{name: name} -> name
    end
  end

  @doc "The online player with `uuid`, or nil."
  def player(uuid), do: Enum.find(PlayerList.all(), &(&1.uuid == uuid))
end
