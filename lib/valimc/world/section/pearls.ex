defmodule Valimc.World.Section.Pearls do
  @moduledoc """
  Players' ender pearls in flight (VMC-097h), which belong to the player who
  threw them (`ThrownEnderpearl`, `ServerPlayer.enderPearls`):

  - **They keep flying.** While its player is online, a pearl holds tickets of
    its own (`Valimc.World.Hold`) as vanilla's `ENDER_PEARL` ticket: the
    chunks within two of it loaded and its own ticking, for 40 ticks, renewed
    when it changes chunk and before they run out.
  - **They leave and come back with their player.** The section tells the
    player's session where each pearl is (`{:pearl, uuid, dimension, record}`),
    every few ticks and when it changes chunk, and when it is gone (`nil` for
    both); the session keeps them with the player (`Valimc.Player.Pearls`) and
    puts them back when it returns. So a pearl whose player is not here is
    removed when it would tick.
  - **They go with a death** when `ender_pearls_vanish_on_death` says so,
    unless the player only left the End through the credits.
  """
  import Valimc.World.Section, only: [put_entities: 2]

  alias Valimc.Data.Grid
  alias Valimc.Entity.Store
  alias Valimc.Player.{Advancements, PlayerList}
  alias Valimc.World.{GameRules, Hold}

  @pearl "minecraft:ender_pearl"
  @gateway Valimc.Data.Blocks.default_state("end_gateway")
  # The tickets' 40 ticks are renewed at half of them.
  @renew 20
  @report 5

  @doc "`projectiles` (`[{id, entry}]`) without the pearls that go with their players."
  def leave(state, projectiles) do
    Enum.reduce(projectiles, {[], state}, fn {id, entry} = projectile, {kept, state} ->
      with uuid when uuid != nil <- owner(entry),
           true <- gone?(PlayerList.find(uuid)) do
        tell(uuid, entry, nil)
        store = state.entities.store
        {:ok, store} = Store.remove(store, store.epoch, id, entry.revision)
        {kept, put_entities(state, store)}
      else
        _ -> {[projectile | kept], state}
      end
    end)
  end

  defp gone?(nil), do: true

  defp gone?({_, player}) do
    player.living.health.value <= 0 and not Map.get(player, :won_game, false) and
      GameRules.get(:ender_pearls_vanish_on_death)
  end

  @doc "After a tick of `projectiles`, of which `moves` go on: the pearls' tickets and reports."
  def follow(state, projectiles, moves) do
    for {id, %{entity: e} = entry} <- projectiles, uuid = owner(entry) do
      case Enum.find(moves, &(&1.id == id)) do
        nil ->
          tell(uuid, entry, nil)

        %{body: body, position: {x, _, z} = position} ->
          chunk = Grid.chunk_key(x, z)
          age = body.data.age
          crossed = chunk != Grid.chunk_key(e.x, e.z) or age <= 1
          if crossed or rem(age, @renew) == 0, do: Hold.pearl(state.dimension, e.uuid, chunk)

          if crossed or rem(age, @report) == 0,
            do: tell(uuid, entry, {state.dimension, Store.body_record(body, e.uuid, position)})
      end
    end

    state
  end

  @doc "A pearl of a player's that went into a gateway counts as its player's (`onInsideBlock`)."
  def entered(%{data: %{travel: {:end_gateway, _}}} = body) do
    if uuid = owner(%{body: body}),
      do: Advancements.trigger(uuid, :enter_block, %{blocks: @gateway})
  end

  def entered(_body), do: :ok

  # The player whose pearl it is.
  defp owner(%{body: %{type: @pearl, data: %{owner: %{player: true, uuid: uuid}}}}), do: uuid
  defp owner(_entry), do: nil

  defp tell(owner, %{entity: %{uuid: uuid}}, where),
    do: send(self(), {:player, owner, {:pearl, uuid, where}})
end
