defmodule Valimc.Player.Camera do
  @moduledoc """
  The entity a spectator looks through (`ServerPlayer.setCamera`, VMC-053q6).

  While it has one, the player goes where the camera is each tick, so that its
  chunks load around it. Sneaking, a teleport, another game mode, and the
  camera's death or removal give the player its own eyes back. The client is
  told by its connection once it knows the entity (`Valimc.Net.Link`). A part
  of the dragon (`part`, VMC-016b2) goes with the dragon's body.
  """
  import Bitwise
  alias Valimc.Data.Grid
  alias Valimc.Entity.Publication
  alias Valimc.Player.{PlayerList, Teleports}
  alias Valimc.World
  alias Valimc.World.Directory

  # Ticks an entity may be in no section, on its way to another one.
  @absence 20

  @doc """
  Look through `target`, `%{uuid, entity_id, dimension, x, y, z, pid: pid}` of
  a player or with `section` for another entity; nil gives the player's own
  eyes back.
  """
  def set(state, nil) do
    if Map.get(state.player, :camera),
      do: state |> clear() |> place(state.player),
      else: state
  end

  def set(%{player: player} = state, target) do
    if match?(%{entity_id: id} when id == target.entity_id, Map.get(player, :camera)) do
      state
    else
      camera =
        target |> Map.take([:uuid, :entity_id, :pid, :section, :part]) |> Map.put(:absent, 0)

      state = clear(state)
      state = place(state, Map.merge(player, Map.take(target, [:dimension, :x, :y, :z])))
      PlayerList.deliver(state.connection, {:camera, target.entity_id, body(camera)})
      %{state | player: Map.put(state.player, :camera, camera)}
    end
  end

  defp place(state, %{dimension: dimension} = at) do
    Teleports.apply(state, %{
      dimension: dimension,
      x: at.x,
      y: at.y,
      z: at.z,
      yaw: state.player.yaw,
      pitch: state.player.pitch
    })
  end

  @doc "The player's own eyes again, where it is (a teleport, another game mode)."
  def clear(state) do
    if Map.get(state.player, :camera) do
      own = state.player.entity_id
      PlayerList.deliver(state.connection, {:camera, own, own})
      %{state | player: Map.delete(state.player, :camera)}
    else
      state
    end
  end

  @doc "A tick of the player: it follows its camera."
  def tick(%{life_stage: :alive, travel: nil, player: %{camera: camera} = player} = state) do
    case locate(camera, player.dimension) do
      {:ok, camera, {x, y, z}, yaw, pitch} ->
        player = %{player | x: x, y: y, z: z, yaw: yaw, pitch: pitch, camera: camera}
        PlayerList.update(state.connection, player)
        state = %{state | player: player}
        if (player.input.shared_flags &&& 2) != 0, do: set(state, nil), else: state

      {:elsewhere, pose} ->
        # `teleportSpectators`: along, with its own eyes.
        Teleports.apply(state, pose)

      :absent when camera.absent < @absence ->
        %{state | player: %{player | camera: %{camera | absent: camera.absent + 1}}}

      :absent ->
        case whereabouts(camera.uuid) do
          %{dimension: dimension} = pose when dimension != player.dimension ->
            Teleports.apply(state, pose)

          _ ->
            set(state, nil)
        end

      :gone ->
        set(state, nil)
    end
  end

  def tick(state), do: state

  @doc "Where the entity with that UUID is and looks, in any dimension, or nil."
  def whereabouts(uuid) do
    case PlayerList.find(uuid) do
      {_, player} ->
        pose(player)

      nil ->
        Enum.find_value(World.entities(), fn
          {{dimension, _, _}, %{uuid: ^uuid, at: {x, y, z}} = view} ->
            {yaw, pitch} = {Map.get(view, :yaw, 0.0), Map.get(view, :pitch, 0.0)}
            %{dimension: dimension, x: x, y: y, z: z, yaw: yaw, pitch: pitch}

          _ ->
            nil
        end)
    end
  end

  defp pose(player), do: Map.take(player, [:dimension, :x, :y, :z, :yaw, :pitch])

  # The entity that is published for the one looked through: a dragon's parts
  # have the ids after its own.
  defp body(%{part: part, entity_id: id}), do: id - part - 1
  defp body(%{entity_id: id}), do: id

  # A part never turns.
  defp at(%{part: part} = camera, %{dragon_parts: parts}) do
    {x0, y0, z0, x1, _, z1} = elem(parts, part)
    {:ok, camera, {(x0 + x1) / 2, y0, (z0 + z1) / 2}, 0.0, 0.0}
  end

  defp at(camera, view),
    do: {:ok, camera, view.at, Map.get(view, :yaw, 0.0), Map.get(view, :pitch, 0.0)}

  defp locate(%{pid: pid} = camera, dimension) do
    case PlayerList.get(pid) do
      {:ok, %{dimension: ^dimension} = player} when player.living.health.value > 0 ->
        {:ok, camera, {player.x, player.y, player.z}, player.yaw, player.pitch}

      {:ok, %{dimension: other} = player}
      when other != dimension and player.living.health.value > 0 ->
        {:elsewhere, pose(player)}

      _ ->
        :gone
    end
  end

  # An entity is published by the section it is in, its last one or, when it
  # moved, one beside it.
  defp locate(%{section: {dimension, sx, sz} = section} = camera, dimension) do
    beside = for dx <- -1..1, dz <- -1..1, {dx, dz} != {0, 0}, do: {dimension, sx + dx, sz + dz}

    Enum.find_value([section | beside], :absent, fn key ->
      with {_, _, %{publication: table}} <- Directory.lookup(key),
           %{uuid: uuid, at: {x, _, z}} = view when uuid == camera.uuid <-
             Publication.view(table, body(camera)) do
        if Map.get(view, :alive, true) do
          camera = %{camera | section: Grid.section(dimension, Grid.chunk_key(x, z)), absent: 0}
          at(camera, view)
        else
          :gone
        end
      else
        _ -> nil
      end
    end)
  end

  defp locate(_camera, _dimension), do: :gone
end
