defmodule Valimc.Player.Camera do
  @moduledoc """
  The entity a spectator looks through (`ServerPlayer.setCamera`, VMC-053q6).

  While it has one, the player goes where the camera is each tick, so that its
  chunks load around it. Sneaking, a teleport, another game mode, and the
  camera's death or removal give the player its own eyes back. The client is
  told by its connection once it knows the entity (`Valimc.Net.Link`).
  """
  import Bitwise
  alias Valimc.Data.Grid
  alias Valimc.Entity.Publication
  alias Valimc.Player.{PlayerList, Teleports}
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
    if match?(%{uuid: uuid} when uuid == target.uuid, Map.get(player, :camera)) do
      state
    else
      camera = target |> Map.take([:uuid, :entity_id, :pid, :section]) |> Map.put(:absent, 0)
      state = clear(state)
      state = place(state, Map.merge(player, Map.take(target, [:dimension, :x, :y, :z])))
      PlayerList.deliver(state.connection, {:camera, target.entity_id})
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
      PlayerList.deliver(state.connection, {:camera, state.player.entity_id})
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

      :absent when camera.absent < @absence ->
        %{state | player: %{player | camera: %{camera | absent: camera.absent + 1}}}

      _gone ->
        set(state, nil)
    end
  end

  def tick(state), do: state

  defp locate(%{pid: pid} = camera, dimension) do
    case PlayerList.get(pid) do
      {:ok, %{dimension: ^dimension} = player} when player.living.health.value > 0 ->
        {:ok, camera, {player.x, player.y, player.z}, player.yaw, player.pitch}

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
           %{uuid: uuid, at: {x, _, z} = at} = view when uuid == camera.uuid <-
             Publication.view(table, camera.entity_id) do
        if Map.get(view, :alive, true) do
          camera = %{camera | section: Grid.section(dimension, Grid.chunk_key(x, z)), absent: 0}
          {:ok, camera, at, Map.get(view, :yaw, 0.0), Map.get(view, :pitch, 0.0)}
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
