defmodule Valimc.World.WardenSpawner do
  @moduledoc """
  The warden a shrieker's fourth warning brings (VMC-045c,
  `SculkShriekerBlockEntity.trySummonWarden`): `SpawnUtil.trySpawnMob` within
  five blocks across and six up or down of it, on any block with a full top,
  where nothing is in the way of its rising out of the ground.
  """
  alias Valimc.Data.{BlockFacts, Box, EntityTypes, Grid, PlayerPose}
  alias Valimc.Entity.{Boat, Body, Spatial, Store}
  alias Valimc.Physics.{BorderSnapshot, CollisionContext, Kernel}
  alias Valimc.World.{Clock, View}

  @warden "minecraft:warden"
  @tries 20
  @across 5
  @up 6
  @width EntityTypes.fetch(@warden).width
  @height EntityTypes.fetch(@warden).height
  # How high it is while it is still in the ground (`getDefaultDimensions`).
  @buried 1.0

  # What is not alive and yet blocks building (`Entity.blocksBuilding`).
  @solid ~w(minecraft:end_crystal minecraft:tnt minecraft:falling_block)

  @doc """
  The new warden's record for the shrieker at `start`, or nil where none
  fits, in the group `state`: its section's to adopt.
  """
  def summon(state, start) do
    {x, y, z} = start
    reach = @across + 1

    view =
      View.load(View.new(state.dimension), {x - reach, y, z - reach, x + reach, y, z + reach})

    border = Clock.border_snapshot(state.dimension)
    bodies = bodies(state, start)

    Enum.find_value(1..@tries, fn _ ->
      with {x, y, z} <- spot(view, border, start),
           at = {x + 0.5, y * 1.0, z + 0.5},
           true <- free?(view, border, bodies, at) do
        {:ok, body} = Body.spawned(@warden, :triggered)
        yaw = :rand.uniform() * 360.0 - 180.0
        body = %{body | yaw: yaw, head_yaw: yaw}
        Store.body_record(body, :crypto.strong_rand_bytes(16), at)
      else
        _ -> nil
      end
    end)
  end

  # `moveToPossibleSpawnPosition` with `ON_TOP_OF_COLLIDER`: from six above a
  # random column down to the first full top with nothing solid over it.
  defp spot(view, border, {x, y, z}) do
    {x, z} = {x + near(), z + near()}

    if BorderSnapshot.contains?(border, {x, z}) == {:ok, true} do
      Enum.find_value((y + @up - 1)..(y - @up - 1)//-1, fn below ->
        with {:ok, floor} <- View.fetch(view, {x, below, z}),
             true <- BlockFacts.flag?(floor, :collision_up),
             {:ok, above} <- View.fetch(view, {x, below + 1, z}),
             true <- empty?(BlockFacts.collision(above)) do
          {x, below + 1, z}
        else
          _ -> nil
        end
      end)
    end
  end

  defp near, do: :rand.uniform(2 * @across + 1) - @across - 1

  defp empty?({:fixed, %{boxes: []}}), do: true
  # Powder snow holds up nobody who is not there yet.
  defp empty?({:context, "minecraft:powder_snow"}), do: true
  defp empty?(_shape), do: false

  # `Warden.checkSpawnObstruction`: no fluid and nobody where it rises, and no
  # collision where it will stand.
  defp free?(view, border, bodies, {x, y, z} = at) do
    half = @width / 2
    buried = {x - half, y, z - half, x + half, y + @buried, z + half}
    standing = put_elem(buried, 4, y + @height)
    extra = Kernel.extra(for({_, solid} <- bodies, solid != nil, do: solid), border)

    dry?(view, buried) and
      not Enum.any?(bodies, fn {box, _} -> box != nil and Box.intersects?(box, buried) end) and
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
  defp bodies(state, {x, _, z}) do
    reach = @across + 4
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
