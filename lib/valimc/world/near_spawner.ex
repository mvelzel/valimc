defmodule Valimc.World.NearSpawner do
  @moduledoc """
  A mob a block brings near it (`SpawnUtil.trySpawnMob`): a shrieker's warden
  (VMC-045c) and a creaking heart's creaking (VMC-043m4), on a block with a
  full top in a random column around it, where nothing is in its way.
  """
  alias Valimc.Data.{BlockFacts, Box, EntityTypes, Grid, PlayerPose}
  alias Valimc.Entity.{Boat, Body, Spatial, Store}
  alias Valimc.Physics.{BorderSnapshot, CollisionContext, Kernel}
  alias Valimc.World.{Clock, View}

  # `needs` is how much of its height wants room free of fluid and of others: a
  # warden is still in the ground then (`getDefaultDimensions`).
  @kinds %{
    "minecraft:warden" => %{
      reason: :triggered,
      tries: 20,
      across: 5,
      up: 6,
      needs: 1.0,
      leaves: true
    },
    "minecraft:creaking" => %{
      reason: :spawner,
      tries: 5,
      across: 16,
      up: 8,
      needs: EntityTypes.fetch("minecraft:creaking").height,
      leaves: false
    }
  }
  @leaves for id <- Valimc.Protocol.Data.tags()["minecraft:block"]["minecraft:leaves"],
              state <- Valimc.Data.Blocks.states(Valimc.Data.Blocks.name(id)),
              into: MapSet.new(),
              do: state

  # What is not alive and yet blocks building (`Entity.blocksBuilding`).
  @solid ~w(minecraft:end_crystal minecraft:tnt minecraft:falling_block)

  @doc """
  The record of a new mob of `type` for the block at `start`, or nil where none
  fits, in the group `state`: its section's to adopt.
  """
  def summon(state, type, start) do
    kind = Map.fetch!(@kinds, type)
    {x, y, z} = start
    reach = kind.across + 1

    view =
      View.load(View.new(state.dimension), {x - reach, y, z - reach, x + reach, y, z + reach})

    border = Clock.border_snapshot(state.dimension)
    bodies = bodies(state, start, kind.across + 4)

    Enum.find_value(1..kind.tries, fn _ ->
      with {x, y, z} <- spot(kind, view, border, start),
           at = {x + 0.5, y * 1.0, z + 0.5},
           true <- free?(kind, EntityTypes.fetch(type), view, border, bodies, at) do
        {:ok, body} = Body.spawned(type, kind.reason)
        yaw = :rand.uniform() * 360.0 - 180.0
        body = %{body | yaw: yaw, head_yaw: yaw}
        Store.body_record(body, :crypto.strong_rand_bytes(16), at)
      else
        _ -> nil
      end
    end)
  end

  # `moveToPossibleSpawnPosition` with `ON_TOP_OF_COLLIDER`: from above a
  # random column down to the first full top with nothing solid over it.
  defp spot(%{up: up, leaves: leaves} = kind, view, border, {x, y, z}) do
    {x, z} = {x + near(kind), z + near(kind)}

    if BorderSnapshot.contains?(border, {x, z}) == {:ok, true} do
      Enum.find_value((y + up - 1)..(y - up - 1)//-1, fn below ->
        with {:ok, floor} <- View.fetch(view, {x, below, z}),
             true <- BlockFacts.flag?(floor, :collision_up),
             true <- leaves or not MapSet.member?(@leaves, floor),
             {:ok, above} <- View.fetch(view, {x, below + 1, z}),
             true <- empty?(BlockFacts.collision(above)) do
          {x, below + 1, z}
        else
          _ -> nil
        end
      end)
    end
  end

  defp near(%{across: across}), do: :rand.uniform(2 * across + 1) - across - 1

  defp empty?({:fixed, %{boxes: []}}), do: true
  # Powder snow holds up nobody who is not there yet.
  defp empty?({:context, "minecraft:powder_snow"}), do: true
  defp empty?(_shape), do: false

  # `checkSpawnObstruction`: no fluid and nobody in the room it needs, and no
  # collision where it will stand.
  defp free?(kind, type, view, border, bodies, {x, y, z} = at) do
    half = type.width / 2
    needed = {x - half, y, z - half, x + half, y + kind.needs, z + half}
    standing = put_elem(needed, 4, y + type.height)
    extra = Kernel.extra(for({_, solid} <- bodies, solid != nil, do: solid), border)

    dry?(view, needed) and
      not Enum.any?(bodies, fn {box, _} -> box != nil and Box.intersects?(box, needed) end) and
      Kernel.colliding?(view, standing, CollisionContext.entity(y, false), extra, at) ==
        {:ok, false}
  end

  # `containsAnyLiquid`: every cell the box touches.
  defp dry?(view, {x0, y0, z0, x1, y1, z1}) do
    cells =
      for x <- floor(x0)..(ceil(x1) - 1),
          y <- floor(y0)..(ceil(y1) - 1),
          z <- floor(z0)..(ceil(z1) - 1),
          do: {x, y, z}

    Enum.all?(cells, fn cell ->
      case View.block(view, cell) do
        nil -> false
        state -> BlockFacts.fluid(state).kind == :empty
      end
    end)
  end

  # Whoever is near: the box that blocks building (or nil) and the one nothing
  # walks through (or nil).
  defp bodies(state, {x, _, z}, reach) do
    {cx0, cz0} = Grid.chunk_key(x - reach, z - reach)
    {cx1, cz1} = Grid.chunk_key(x + reach, z + reach)
    chunks = for cx <- cx0..cx1, cz <- cz0..cz1, into: MapSet.new(), do: {cx, cz}

    entities =
      for {_, %{resource: %{entities: %{store: store}}}} <- state.sections,
          kind <- [:mob, :object],
          {_, %{entity: e, body: body}} <-
            Spatial.in_chunks(store.spatial, store.entries, chunks, kind),
          at = {e.x * 1.0, e.y * 1.0, e.z * 1.0},
          building = if(kind == :mob or solid?(body.type), do: Body.box(body, at)),
          solid = Body.collider(body, at),
          building != nil or solid != nil,
          do: {building, solid}

    players =
      for {_, %{session: %{player: player}}} <- state.players,
          player.dimension == state.dimension,
          player.game_mode.current != :spectator,
          do: {box(player), nil}

    entities ++ players
  end

  defp box(player) do
    {:ok, %{box: box}} = PlayerPose.geometry(player.pose, {player.x, player.y, player.z})
    box
  end

  defp solid?(type),
    do: type in @solid or Boat.boat?(type) or String.ends_with?(type, "minecart")
end
