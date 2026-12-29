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
    it stood (`stranded/2`); a teleport, a respawn and a death's end get it
    off without one (`leave/2`).
  - A mob (VMC-046c2) turns the player as it faces when it gets on, shows it
    the effects it has, jumps when its driver's client says so (`jump/1`), and
    some let go of a player whose eyes are under water (`dive/2`). A pig or a
    strider goes by the stick its rider holds, which the session says when it
    changes, and faster for a while when it is used (`spur/3`, VMC-046d1).
    A nautilus gives its first rider breath under water (VMC-046d3).
  - A vehicle goes with its only player out of the game (`quit/1`), and with
    its first through a portal (`travel/2`): its section gives up its record
    and those of the mobs on it, which the player's own state keeps
    (`root_vehicle`) until a section of the player's group takes them in and
    seats the player (`tick/1`). Each step is one callback of a group that
    hosts both, so one frame moves the vehicle from the one file to the
    other (VMC-046a4). Other players on it follow it on their own (`awaits`).
  """
  require Logger
  import Bitwise
  import Valimc.Protocol.Codec, only: [send_packets: 2]
  alias Valimc.Data.{EntityTypes, Float32, Grid, Mth}
  alias Valimc.Entity.{Boat, Cart, Vehicle}
  alias Valimc.Living.PlayerBody
  alias Valimc.Physics.Kernel
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Advancements, Input, Movement, Noise, Placement, PlayerList, Portals}
  alias Valimc.Player.{Statistics, Teleports, Travel, Vitals}
  alias Valimc.Protocol.{EntityPackets, ItemTypes, Packets}
  alias Valimc.World
  alias Valimc.World.{Clock, GameTick, Region, View}

  # `Entity.boardingCooldown`: ticks after getting off without getting on.
  @cooldown 60
  # Ticks a vehicle may be silent (its section moves to another group)
  # before the player is on its own.
  @silence 100
  # Ticks a returning vehicle waits for its own place to be the group's before
  # it comes back at its player's, and a player for the vehicle it follows.
  @patience 100
  # Ticks between resets of a vehicle its passenger wrongly moves.
  @reset 20
  # `Player.getDismountPoses`.
  @poses [:standing, :crouching, :swimming]
  @still {0.0, 0.0, 0.0}
  # `FoodOnAStickItem`: whom an item steers, and what spurring it on costs.
  @sticks %{
    ItemTypes.id("carrot_on_a_stick") => {"minecraft:pig", 7},
    ItemTypes.id("warped_fungus_on_a_stick") => {"minecraft:strider", 1}
  }
  @steered Enum.map(Map.values(@sticks), &elem(&1, 0))
  @nautiluses ~w(minecraft:nautilus minecraft:zombie_nautilus)
  @happy_ghast "minecraft:happy_ghast"
  # Mobs with more than one place.
  @seats %{"minecraft:camel" => 2, "minecraft:camel_husk" => 2, @happy_ghast => 4}
  @breath Valimc.Data.EffectTypes.id("breath_of_the_nautilus")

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
      sit(state, player, ride)
    else
      :full -> :full
      # Its own vehicle has a place for nobody else, or for it.
      true -> if length(vehicle.passengers) < seats(view.type), do: state, else: :full
      _ -> state
    end
  end

  @doc """
  What of `:boat` and `:nautilus` the player steers, its first rider and a
  nautilus saddled (`getControllingPassenger`); nil for anything else.
  """
  def drives(%{entity_id: id, vehicle: %{type: type, passengers: [id | _]} = vehicle}) do
    cond do
      Boat.boat?(type) -> :boat
      type in @nautiluses and Map.get(vehicle, :driven, false) -> :nautilus
      true -> nil
    end
  end

  def drives(_player), do: nil

  defp seats(type),
    do: if(Vehicle.vehicle?(type), do: Vehicle.seats(type), else: Map.get(@seats, type, 1))

  @doc "Where what the player rides stands, itself on foot; nil on a happy ghast."
  def root(%{vehicle: %{type: @happy_ghast}}), do: nil
  def root(%{vehicle: %{position: at}}), do: at
  def root(%{x: x, y: y, z: z}), do: {x * 1.0, y * 1.0, z * 1.0}

  @doc """
  `/ride … mount` (VMC-053q3) on the vehicle `uuid` at `position`: at once
  where this group holds it, else the player goes to it and gets on there.
  """
  def mount(%{player: player} = state, %{uuid: uuid, position: {x, y, z}} = vehicle) do
    key = Grid.region_key(Grid.chunk_key(x, z))
    rider = %{uuid: player.uuid, id: player.entity_id, able: true, force: true}

    case Region.ride(local(player.dimension, key), uuid, {:board, rider}) do
      {:ok, ride} ->
        {state, player} = leave(state, player)
        sit(state, player, ride)

      _ ->
        pose = %{x: x, y: y, z: z, yaw: player.yaw, pitch: player.pitch}
        state = Teleports.apply(state, Map.put(pose, :dimension, vehicle.dimension))
        awaits = %{uuid: uuid, key: key, left: @patience, force: true}
        %{state | player: Map.put(state.player, :awaits, awaits)}
    end
  end

  @doc "The mob `from` it rides became `onto`, which it gets on (`ConversionType.SINGLE`)."
  def remount(%{life_stage: :alive, player: player} = state, from, onto) do
    case Map.get(player, :vehicle) do
      %{uuid: uuid} when uuid != from -> state
      _ -> mount(state, onto)
    end
  end

  def remount(state, _from, _onto), do: state

  defp sit(state, player, ride) do
    Noise.make_near(player, :entity_mount, ride.position)
    # Its ground flag stays as it was, as nothing moves a passenger.
    motion = %{player.motion | known_movement: @still}
    player = %{player | pose: :standing, motion: motion}
    player = seated(player, Map.put(scaled(player, ride), :silent, 0))
    if player.pose != state.player.pose, do: send_packets(state, [pose(player)])
    state = Movement.place(state, player, :keep)
    effects(state, ride.id, [], Map.get(ride, :effects, []))
    send_packets(state, [EntityPackets.passengers(ride.id, ride.passengers)])
    state
  end

  @doc "The vehicle's section tells where the player sits, once a tick."
  def follow(%{player: %{vehicle: %{uuid: uuid} = old} = player} = state, %{uuid: uuid} = ride) do
    ride = scaled(player, ride)

    cond do
      player.living.health.death_ticks >= 20 ->
        elem(leave(state, player), 0)

      state.life_stage == :alive and sneaking?(player) ->
        # `Player.rideTick`: it stands up as it gets off.
        input = %{player.input | shared_flags: player.input.shared_flags &&& bnot(2)}
        get_off(%{state | player: %{player | input: input}})

      true ->
        rode(player, ride)
        effects(state, ride.id, Map.get(old, :effects, []), Map.get(ride, :effects, []))
        motion = known(player.motion, old.position, ride.position)
        moved = Map.merge(ride, %{silent: 0, speed: motion.known_movement})

        # A driver moves as its client says (`driven/4`), another as it is carried.
        player =
          if match?([id | _] when id == player.entity_id, ride.passengers),
            do: player,
            else: %{player | motion: motion}

        player = seated(player, Map.merge(old, moved))
        PlayerList.update(state.connection, player)
        breathe(%{state | player: player})
    end
  end

  # A vehicle the player left while it could not be told.
  def follow(state, ride) do
    Region.ride(owner(state.player.dimension, ride.key), ride.uuid, {:leave, state.player.uuid})
    state
  end

  # `AbstractNautilus.applyEffects`: its first rider breathes under water.
  defp breathe(%{player: %{vehicle: vehicle, entity_id: id} = player} = state) do
    with %{type: type, passengers: [^id | _]} when type in @nautiluses <- vehicle,
         true <-
           not is_map_key(player.living.effects, @breath) or rem(GameTick.current(), 40) == 0,
         {:ok, _, next} <- Vitals.apply_effect(state, @breath, [{60, 0, true, true, true}]) do
      next
    else
      _ -> state
    end
  end

  # The effects its mob has, which its rider's client reckons its jumps with
  # (`sendEffectToPassengers`).
  defp effects(_state, _id, [], []), do: :ok

  defp effects(state, id, old, new) do
    known = Map.new(old)

    changed =
      for {effect, {ticks, amplifier, _, _, _} = rung} <- new,
          not match?({left, ^amplifier, _, _, _} when left >= ticks, known[effect]),
          do: Valimc.Living.Packets.update_effect(id, effect, rung, false)

    gone = for {effect, _} <- old, not List.keymember?(new, effect, 0), do: effect
    packets = changed ++ Enum.map(gone, &Packets.remove_effect(id, &1))
    if packets != [], do: send_packets(state, packets)
  end

  # `ServerPlayer.checkRidingStatistics`: how far its vehicle took it.
  defp rode(player, %{type: type, seat: {x, y, z}}) do
    {dx, dy, dz} = {x - player.x, y - player.y, z - player.z}
    metres = Float32.round(:math.sqrt(dx * dx + dy * dy + dz * dz))
    cm = floor(Float32.round(metres * 100.0) + 0.5)
    kind = distance(type)
    if cm > 0 and kind != nil, do: Statistics.award(player.uuid, kind, cm)
  end

  defp distance(type) do
    cond do
      Cart.cart?(type) -> :minecart_one_cm
      Vehicle.vehicle?(type) -> :boat_one_cm
      EntityTypes.fetch(type).dismount == :beside -> :horse_one_cm
      type == "minecraft:pig" -> :pig_one_cm
      type == "minecraft:strider" -> :strider_one_cm
      type == "minecraft:happy_ghast" -> :happy_ghast_one_cm
      type in @nautiluses -> :nautilus_one_cm
      true -> nil
    end
  end

  # A larger player sits lower, with its legs further down.
  defp scaled(player, ride), do: Map.update!(ride, :seat, &PlayerBody.seated(player, &1))

  defp seated(player, %{seat: {x, y, z}, type: type} = ride) do
    # A boat keeps the water from its riders; what others wade into is not known.
    wet = if Boat.boat?(type), do: false

    motion = %{
      player.motion
      | velocity: @still,
        fall_distance: 0.0,
        wet: wet
    }

    Map.put(%{player | x: x, y: y, z: z, motion: motion}, :vehicle, ride)
  end

  @doc """
  A tick of a rider: its vehicle has been silent for one more. One whose
  vehicle left with it brings it back, one that follows its vehicle looks
  for it.
  """
  def tick(%{player: %{vehicle: %{silent: silent} = vehicle} = player} = state) do
    if silent >= @silence,
      do: off(state, vehicle.passengers -- [player.entity_id], vehicle.position, :gone),
      else: holding(%{state | player: %{player | vehicle: %{vehicle | silent: silent + 1}}})
  end

  def tick(%{player: %{root_vehicle: [_ | _]}, travel: nil} = state), do: restore(state)

  def tick(%{player: %{awaits: %{left: left} = awaits} = player, travel: nil} = state) do
    force = Map.get(awaits, :force, false)
    rider = %{uuid: player.uuid, id: player.entity_id, able: true, force: force}

    with :alive <- state.life_stage,
         {:ok, ride} <-
           Region.ride(local(player.dimension, awaits.key), awaits.uuid, {:board, rider}) do
      sit(state, Map.delete(player, :awaits), ride)
    else
      _ when left > 0 -> %{state | player: %{player | awaits: %{awaits | left: left - 1}}}
      _ -> %{state | player: Map.delete(player, :awaits)}
    end
  end

  def tick(state), do: state

  @doc "Leaving the game (`PlayerList.remove`): a vehicle with no other player on it goes too."
  def quit(%{life_stage: :alive, player: %{vehicle: %{}} = player} = state) do
    case ask(player, {:take, player.uuid, :alone}) do
      {:ok, records} -> aboard(state, records)
      _ -> elem(leave(state, player), 0)
    end
  end

  def quit(state), do: elem(leave(state, state.player), 0)

  defp aboard(state, records) do
    player = state |> alone(state.player) |> Map.put(:root_vehicle, records)
    %{state | player: player}
  end

  @doc """
  The vehicle's portal leads to `target` (`Entity.teleport`): the player goes
  there at its seat, and its first player takes the vehicle.
  """
  def travel(
        %{life_stage: :alive, travel: nil, player: %{vehicle: %{uuid: uuid}} = player} = state,
        %{uuid: uuid, target: target, position: {x, y, z}} = from
      ) do
    mine =
      Map.merge(target, %{
        x: target.x + player.x - x,
        y: target.y + player.y - y,
        z: target.z + player.z - z,
        yaw: Mth.wrap(target.yaw + player.yaw - from.yaw),
        pitch: player.pitch,
        vehicle: %{uuid: uuid, target: target, takes: from.first == player.uuid}
      })

    # Within a dimension (an end gateway) it moves at once.
    if target.dimension == player.dimension do
      case embark(state, mine) do
        {:ok, state} ->
          Portals.arrived(state, {:ok, mine})

        # A plan holds its section's store for some milliseconds.
        :busy ->
          Process.send_after(self(), {:player, player.uuid, {:vehicle_travel, from}}, 50)
          state
      end
    else
      Portals.arrived(state, {:ok, mine})
    end
  end

  def travel(state, _travel), do: state

  @doc "What a travel to `target` does to its vehicle: `{:ok, state}`, or `:busy` for now."
  def embark(%{player: %{vehicle: %{uuid: uuid}} = player} = state, %{vehicle: %{uuid: uuid} = v}) do
    if v.takes do
      case ask(player, {:take, player.uuid, :first}) do
        {:ok, records} -> {:ok, aboard(state, moved(records, v.target))}
        :busy -> :busy
        _ -> {:ok, elem(leave(state, player), 0)}
      end
    else
      {state, _} = leave(state, player)
      key = Grid.region_key(Grid.chunk_key(v.target.x, v.target.z))
      awaits = %{uuid: uuid, key: key, left: @patience}
      {:ok, %{state | player: Map.put(state.player, :awaits, awaits)}}
    end
  end

  def embark(state, _target), do: {:ok, state}

  # The vehicle at `target` and what is on it as far from it as before.
  defp moved([%{x: x, y: y, z: z, rotation: {yaw, _, _}} = vehicle | _] = records, target) do
    turn = target.yaw - yaw

    [first | riders] =
      for %{rotation: {yaw, pitch, head}} = record <- records do
        %{
          record
          | x: record.x + target.x - x,
            y: record.y + target.y - y,
            z: record.z + target.z - z,
            rotation: {Mth.wrap(yaw + turn), pitch, Mth.wrap(head + turn)}
        }
      end

    vehicle = %{
      first
      | rotation: {target.yaw, target.pitch, target.yaw},
        velocity: target.velocity,
        data: vehicle.data
    }

    [Map.put(vehicle, :portal_cooldown, Travel.cooldown()) | riders]
  end

  # `ServerPlayer.loadAndSpawnParentVehicle`, once the group holds its place.
  defp restore(%{player: %{root_vehicle: records} = player} = state) do
    waited = Map.get(player, :returning, 0)

    records =
      if waited >= @patience or far?(records, player), do: here(records, player), else: records

    [%{x: x, z: z, uuid: uuid} | _] = records

    rider =
      if state.life_stage == :alive and player.game_mode.current != :spectator,
        do: %{uuid: player.uuid, id: player.entity_id}

    owner = local(player.dimension, Grid.region_key(Grid.chunk_key(x, z)))
    back = player |> Map.put(:root_vehicle, nil) |> Map.delete(:returning)

    case Region.ride(owner, uuid, {:return, records, rider}) do
      {:ok, nil} ->
        %{state | player: back}

      {:ok, ride} ->
        sit(state, back, ride)

      {:refused, reason} ->
        Logger.warning("A returning player's vehicle is lost: #{inspect(reason)}")
        %{state | player: back}

      _ ->
        %{state | player: Map.put(player, :returning, waited + 1)}
    end
  end

  # The player went elsewhere before its vehicle was back.
  defp far?([%{x: x, y: y, z: z} | _], player),
    do: abs(x - player.x) > 8.0 or abs(y - player.y) > 8.0 or abs(z - player.z) > 8.0

  defp here([%{x: x, y: y, z: z} | _] = records, player) do
    for record <- records do
      %{
        record
        | x: record.x + player.x - x,
          y: record.y + player.y - y,
          z: record.z + player.z - z
      }
    end
  end

  # The section `key` if this group owns it.
  defp local(dimension, key) do
    case owner(dimension, key) do
      {pid, _} = owner when pid == self() -> owner
      _ -> nil
    end
  end

  @doc "Get off beside the vehicle (`stopRiding`); while its section is busy, not yet."
  def get_off(%{player: %{vehicle: %{}} = player} = state) do
    case ask(player, {:leave, player.uuid}) do
      {:ok, left} -> off(state, left.passengers, left.position, left.way, left.size)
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
        off(
          state,
          vehicle.passengers -- [player.entity_id],
          left.position,
          if(left.gone, do: :gone, else: left.way),
          left.size
        )

  def stranded(state, _left), do: state

  # Put down near the vehicle at `at`, or where it stood (`dismountVehicle`).
  defp off(state, others, at, way, size \\ {0.0, 0.0}) do
    vehicle = state.player.vehicle
    Noise.make_near(state.player, :entity_dismount, at)
    let_go(state, vehicle, others)
    player = alone(state, state.player)
    way = with {:beside, yaw} <- way, do: {:beside, yaw, not state.player.left_handed}

    heights =
      for pose <- if(way == :gone, do: [:standing], else: @poses) do
        {:ok, size} = PlayerBody.dimensions(player, pose)
        size["height"]
      end

    {:ok, %{"width" => width}} = PlayerBody.dimensions(player, :standing)

    rider = %{
      position: {player.x, player.y, player.z},
      width: width,
      heights: heights,
      yaw: player.yaw * 1.0
    }

    view = View.new(player.dimension)

    {{x, y, z}, pose} =
      case Kernel.get_off(view, at, size, rider, way, Clock.border_snapshot(player.dimension)) do
        {:ok, {place, index}} when index != nil -> {place, Enum.at(@poses, index)}
        {:ok, {place, nil}} -> {place, player.pose}
        _ -> {rider.position, player.pose}
      end

    player = %{player | x: x, y: y, z: z, pose: pose}
    if pose != state.player.pose, do: send_packets(state, [pose(player)])
    Movement.place(state, player, :keep)
  end

  @doc "Its vehicle landed on `block` after falling `distance`, and it with it."
  def landed(%{life_stage: :alive, player: %{vehicle: %{}}} = state, {block, distance}) do
    {:ok, call} = Valimc.Living.Landing.call(block, distance, false)
    Vitals.apply_landing(state, call)
  end

  def landed(state, _fall), do: state

  @doc """
  Where a passenger of a minecart wants to go by its keys
  (`getLastClientMoveIntent`), or nil.
  """
  def intent(%{vehicle: %{type: "minecraft:minecart"}, input: input, yaw: yaw}) do
    way = fn one, other ->
      case {Input.pressed?(input, one), Input.pressed?(input, other)} do
        {same, same} -> 0.0
        {true, _} -> 1.0
        _ -> -1.0
      end
    end

    {left, forward} = {way.(:left, :right), way.(:forward, :backward)}
    long = left * left + forward * forward

    if long > 0.0 do
      {x, z} = {left / :math.sqrt(long), forward / :math.sqrt(long)}
      turn = Float32.round(Float32.round(yaw) * Float32.round(:math.pi() / 180))
      {sin, cos} = {Mth.sin(turn), Mth.cos(turn)}
      {x * cos - z * sin, 0.0, z * cos + x * sin}
    end
  end

  def intent(_player), do: nil

  @doc """
  Stop riding without a place to stand (`removeVehicle`): `{state,
  player}`, `player` the one that goes on elsewhere.
  """
  def leave(%{player: %{vehicle: %{} = vehicle} = rider} = state, player) do
    Noise.make_near(rider, :entity_dismount, vehicle.position)

    others =
      case ask(rider, {:leave, rider.uuid}) do
        {:ok, left} -> left.passengers
        _ -> vehicle.passengers -- [rider.entity_id]
      end

    let_go(state, vehicle, others)
    {%{state | player: alone(state, rider)}, alone(state, player)}
  end

  def leave(state, player), do: {state, player}

  # `ServerPlayer.removeVehicle`.
  defp let_go(state, vehicle, others) do
    effects(state, vehicle.id, Map.get(vehicle, :effects, []), [])
    send_packets(state, [EntityPackets.passengers(vehicle.id, others)])
  end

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
        input = player.input
        forward = Input.pressed?(input, :forward) and not Input.pressed?(input, :backward)
        move = Map.put(move, :forward, forward)
        if Input.loaded?(input), do: driven(state, player, vehicle, move), else: state

      _ ->
        state
    end
  end

  defp driven(state, %{entity_id: id} = player, %{passengers: [id | _]} = vehicle, move) do
    case ask(player, {:drive, player.uuid, move}) do
      {:ok, key, rests} ->
        dy = elem(move.position, 1) - elem(vehicle.position, 1)
        rested = Map.get(vehicle, :rests, true)
        # Without a fall it stands as it stood (`Entity.move`).
        rests = if dy == 0.0, do: rested, else: rests
        vehicle = vehicle |> Map.put(:rests, rests) |> Map.put(:key, key)
        motion = known(player.motion, vehicle.position, move.position)
        vehicle = %{vehicle | position: move.position}
        state = %{state | player: %{player | vehicle: vehicle, motion: motion}}
        Valimc.Player.Floating.drove(state, vehicle.type, dy, move.position, rested)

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

  # A rider's `getKnownMovement`: how its vehicle went.
  defp known(motion, {ox, oy, oz}, {x, y, z}),
    do: %{motion | known_movement: {x - ox, y - oy, z - oz}, received: true}

  @doc "`START_RIDING_JUMP`: its driver's client makes the mob jump (`handleStartJump`)."
  def jump(
        %{life_stage: :alive, player: %{entity_id: id, vehicle: %{passengers: [id | _]}} = player} =
          state
      ) do
    ask(player, {:jump, player.uuid})
    state
  end

  def jump(state), do: state

  # The section of a mob that goes by its rider's stick knows what it holds.
  defp holding(%{player: %{vehicle: %{type: type} = vehicle} = player} = state)
       when type in @steered do
    items = {held(state, :main), held(state, :off)}

    if Map.get(vehicle, :holds) != items and ask(player, {:hold, player.uuid, items}) == :ok,
      do: %{state | player: %{player | vehicle: Map.put(vehicle, :holds, items)}},
      else: state
  end

  defp holding(state), do: state

  defp held(state, hand) do
    case Inventory.held(state.inventory, hand) do
      %{item_id: id} -> id
      nil -> 0
    end
  end

  @doc "Whether `stack` steers a mob (`FoodOnAStickItem`)."
  def stick?(%{item_id: id}), do: is_map_key(@sticks, id)
  def stick?(_stack), do: false

  @doc """
  `FoodOnAStickItem.use`: the mob the player steers with `stack` in `hand`
  runs faster for a while, which wears the stick down to a fishing rod.
  """
  def spur(state, hand, %{item_id: id} = stack) do
    {type, cost} = @sticks[id]
    %{player: %{entity_id: own}} = state = holding(state)

    with %{type: ^type, passengers: [^own | _]} <- state.player.vehicle,
         :ok <- ask(state.player, {:boost, state.player.uuid}) do
      state = Valimc.Player.Swing.used(state, hand)
      spent = Placement.wear_held(state, hand, cost, "fishing_rod")

      if Inventory.held(spent.inventory, hand) != stack,
        do: Advancements.trigger(spent.player.uuid, :item_durability_changed, %{item: stack})

      spent
    else
      _ ->
        Statistics.used(state, stack)
        state
    end
  end

  @doc """
  A rider whose eyes are in water (`water`) gets off a mob that does not carry
  it there (`LivingEntity.baseTick`, `#dismounts_underwater`).
  """
  def dive(%{player: %{vehicle: %{type: type}}} = state, true) do
    if EntityTypes.tag?(type, "dismounts_underwater"),
      do: get_off(state),
      else: state
  end

  def dive(state, _water), do: state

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
