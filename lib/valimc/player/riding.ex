defmodule Valimc.Player.Riding do
  @moduledoc """
  The player as a passenger (VMC-046a2). While it rides, its `vehicle` is
  what the section holding the vehicle last said of it
  (`Valimc.World.Section.Riding.ride/3`); the vehicle's body decides who
  rides it, so a player whose vehicle never speaks of it stops riding.

  - Its place is its seat (`follow/2`, each tick); move packets only turn it.
    It is hosted by the group of its vehicle's section, wherever the seat is
    (`Valimc.Player.Host`).
  - The first passenger drives: its `move_vehicle` packets are checked by the
    vehicle's section, which answers one it refuses with the vehicle's own
    place (`drive/2`).
  - Sneaking, or losing the vehicle, gets it off beside the vehicle or where
    it stood (`stranded/2`); a teleport, a respawn, a death's end and
    leaving the game get it off without one (`leave/2`).
  """
  import Bitwise
  import Valimc.Protocol.Codec, only: [send_packets: 2]
  alias Valimc.Data.{EntityTypes, Float32, Grid}
  alias Valimc.Entity.Boat
  alias Valimc.Physics.Kernel
  alias Valimc.Player.{Input, Movement, PlayerList, Statistics}
  alias Valimc.Protocol.{EntityPackets, Packets}
  alias Valimc.World
  alias Valimc.World.{Clock, Region, View}

  # `Entity.boardingCooldown`: ticks after getting off without getting on.
  @cooldown 60
  # Ticks a vehicle may be silent (its section moves to another group)
  # before the player is on its own.
  @silence 100
  # Ticks between resets of a vehicle its passenger wrongly moves.
  @reset 20
  # `Player.getDismountPoses`, with their heights.
  @poses [standing: 1.8, crouching: 1.5, swimming: 0.6]
  @width 0.6
  @still {0.0, 0.0, 0.0}

  @doc """
  Get on the vehicle of `view` (`Entity.startRiding`), leaving another: the
  state, or `:full` when the vehicle has no place for the player.
  """
  def board(%{player: player} = state, view, owner) do
    vehicle = Map.get(player, :vehicle)
    now = state.simulation_clock.tick

    able = not sneaking?(player) and Map.get(player, :boards_at, 0) <= now
    rider = %{uuid: player.uuid, id: player.entity_id, able: able}

    with false <- vehicle != nil and vehicle.uuid == view.uuid,
         {:ok, ride} <- Region.ride(owner, view.uuid, {:board, rider}) do
      {state, player} = leave(state, player)
      # Its ground flag stays as it was, as nothing moves a passenger.
      player = seated(%{player | pose: :standing}, Map.put(ride, :silent, 0))
      if player.pose != state.player.pose, do: send_packets(state, [pose(player)])
      state = Movement.place(state, player, :keep)
      send_packets(state, [EntityPackets.passengers(ride.id, ride.passengers)])
      state
    else
      :full -> :full
      # Its own vehicle has a place for nobody else, or for it.
      true -> if length(vehicle.passengers) < Boat.seats(view.type), do: state, else: :full
      _ -> state
    end
  end

  @doc "The vehicle's section tells where the player sits, once a tick."
  def follow(%{player: %{vehicle: %{uuid: uuid} = old} = player} = state, %{uuid: uuid} = ride) do
    cond do
      player.living.health.death_ticks >= 20 ->
        elem(leave(state, player), 0)

      state.life_stage == :alive and sneaking?(player) ->
        # `Player.rideTick`: it stands up as it gets off.
        input = %{player.input | shared_flags: player.input.shared_flags &&& bnot(2)}
        get_off(%{state | player: %{player | input: input}})

      true ->
        rode(player, ride)
        player = seated(player, old |> Map.merge(ride) |> Map.put(:silent, 0))
        PlayerList.update(state.connection, player)
        %{state | player: player}
    end
  end

  # A vehicle the player left while it could not be told.
  def follow(state, ride) do
    Region.ride(owner(state.player.dimension, ride.key), ride.uuid, {:leave, state.player.uuid})
    state
  end

  # `ServerPlayer.checkRidingStatistics`: how far its vehicle took it.
  defp rode(player, %{type: type, seat: {x, y, z}}) do
    {dx, dy, dz} = {x - player.x, y - player.y, z - player.z}
    metres = Float32.round(:math.sqrt(dx * dx + dy * dy + dz * dz))
    cm = floor(Float32.round(metres * 100.0) + 0.5)
    if cm > 0 and Boat.boat?(type), do: Statistics.award(player.uuid, :boat_one_cm, cm)
  end

  defp seated(player, %{seat: {x, y, z}} = ride) do
    motion = %{player.motion | velocity: @still, fall_distance: 0.0, known_movement: @still}
    Map.put(%{player | x: x, y: y, z: z, motion: motion}, :vehicle, ride)
  end

  @doc "A tick of a rider: its vehicle has been silent for one more."
  def tick(%{player: %{vehicle: %{silent: silent} = vehicle} = player} = state) do
    if silent >= @silence,
      do: off(state, vehicle.passengers -- [player.entity_id], vehicle.position, true),
      else: %{state | player: %{player | vehicle: %{vehicle | silent: silent + 1}}}
  end

  def tick(state), do: state

  @doc "Get off beside the vehicle (`stopRiding`); while its section is busy, not yet."
  def get_off(%{player: %{vehicle: %{}} = player} = state) do
    case ask(player, {:leave, player.uuid}) do
      {:ok, left} -> off(state, left.passengers, left.position, false, left.size)
      _ -> state
    end
  end

  def get_off(state), do: state

  @doc "The vehicle is gone, or threw the player out."
  def stranded(
        %{player: %{vehicle: %{uuid: uuid} = vehicle} = player} = state,
        %{vehicle: uuid} = left
      ),
      do:
        off(state, vehicle.passengers -- [player.entity_id], left.position, left.gone, left.size)

  def stranded(state, _left), do: state

  # Put down near the vehicle at `at`, or where it stood (`dismountVehicle`).
  defp off(state, others, at, gone, size \\ {0.0, 0.0}) do
    vehicle = state.player.vehicle
    send_packets(state, [EntityPackets.passengers(vehicle.id, others)])
    player = alone(state, state.player)
    heights = if gone, do: [Keyword.fetch!(@poses, :standing)], else: Keyword.values(@poses)

    rider = %{
      position: {player.x, player.y, player.z},
      width: @width,
      heights: heights,
      yaw: player.yaw * 1.0
    }

    view = View.new(player.dimension)

    {{x, y, z}, pose} =
      case Kernel.get_off(view, at, size, rider, gone, Clock.border_snapshot(player.dimension)) do
        {:ok, {place, index}} when index != nil -> {place, elem(Enum.at(@poses, index), 0)}
        {:ok, {place, nil}} -> {place, player.pose}
        _ -> {rider.position, player.pose}
      end

    player = %{player | x: x, y: y, z: z, pose: pose}
    if pose != state.player.pose, do: send_packets(state, [pose(player)])
    Movement.place(state, player, :keep)
  end

  @doc """
  Stop riding without a place to stand (`removeVehicle`): `{state,
  player}`, `player` the one that goes on elsewhere.
  """
  def leave(%{player: %{vehicle: %{} = vehicle} = rider} = state, player) do
    others =
      case ask(rider, {:leave, rider.uuid}) do
        {:ok, left} -> left.passengers
        _ -> vehicle.passengers -- [rider.entity_id]
      end

    send_packets(state, [EntityPackets.passengers(vehicle.id, others)])
    {%{state | player: alone(state, rider)}, alone(state, player)}
  end

  def leave(state, player), do: {state, player}

  defp alone(state, player) do
    player
    |> Map.put(:vehicle, nil)
    |> Map.put(:boards_at, state.simulation_clock.tick + @cooldown)
  end

  @doc "`move_vehicle` (`handleMoveVehicle`): the client says where its vehicle is."
  def drive(
        state,
        <<x::float-64, y::float-64, z::float-64, yaw::float-32, pitch::float-32, ground>>
      )
      when ground in 0..1 do
    move = %{position: {x, y, z}, yaw: yaw, pitch: pitch, on_ground: ground == 1}

    case state do
      %{player: %{vehicle: %{} = vehicle} = player, teleport_pending: false} ->
        if Input.loaded?(player.input), do: driven(state, player, vehicle, move), else: state

      _ ->
        state
    end
  end

  defp driven(state, %{entity_id: id} = player, %{passengers: [id | _]} = vehicle, move) do
    case ask(player, {:drive, player.uuid, move}) do
      {:ok, key} ->
        vehicle = %{vehicle | key: key, position: move.position}
        %{state | player: %{player | vehicle: vehicle}}

      {:correct, position, yaw, pitch} ->
        send_packets(state, [Packets.move_vehicle(position, yaw, pitch)])
        state

      _ ->
        state
    end
  end

  # A passenger that believes it drives is shown the vehicle's place.
  defp driven(state, player, %{position: {x, y, z}} = vehicle, %{position: {tx, ty, tz}}) do
    now = state.simulation_clock.tick
    far = (tx - x) * (tx - x) + (ty - y) * (ty - y) + (tz - z) * (tz - z)

    if far > 1.0 or now - Map.get(vehicle, :reset, now - @reset - 1) > @reset do
      send_packets(state, [Packets.move_vehicle(vehicle.position, vehicle.yaw, 0.0)])
      %{state | player: %{player | vehicle: Map.put(vehicle, :reset, now)}}
    else
      state
    end
  end

  @doc "`paddle_boat`: which paddles its driver moves."
  def paddle(
        %{player: %{entity_id: id, vehicle: %{passengers: [id | _]}} = player} = state,
        paddles
      ) do
    ask(player, {:paddle, player.uuid, paddles})
    state
  end

  def paddle(state, _paddles), do: state

  @doc """
  The box a player picks things up with, before its reach (1, 0.5, 1) is
  added: a rider's takes in its vehicle's, and reaches no higher.
  """
  def touch(%{vehicle: %{type: type, position: {x, y, z}}}, {x0, y0, z0, x1, y1, z1}) do
    %{width: width, height: height} = EntityTypes.fetch(type)
    half = width / 2

    {min(x0, x - half), min(y0, y) + 0.5, min(z0, z - half), max(x1, x + half),
     max(y1, y + height) - 0.5, max(z1, z + half)}
  end

  def touch(_player, box), do: box

  defp ask(%{vehicle: vehicle, dimension: dimension}, action),
    do: Region.ride(owner(dimension, vehicle.key), vehicle.uuid, action)

  defp owner(dimension, key) do
    case World.existing_owner(Grid.section(dimension, key, :section)) do
      {:ok, owner} -> owner
      _ -> nil
    end
  end

  defp sneaking?(player), do: (player.input.shared_flags &&& 2) != 0
  defp pose(player), do: Valimc.Player.Packets.player_pose(player)
end
