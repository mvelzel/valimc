defmodule Valimc.World.PlayerTracker do
  @moduledoc """
  A hosted player's replication state in its group (VMC-077i4), as vanilla's
  `ServerEntity` for a player. Every second tick (a player's update
  interval), and whenever its data changed, the packets of what changed are
  encoded once for every observer and go into the frame of the section the
  player stands in (`Valimc.Entity.Publication`):

  - a relative move (`Pos`, `PosRot` or `Rot`) with the player's rotation and
    ground flag, or an absolute sync when the ground flag changed, the move
    is too long for a delta or 400 updates passed;
  - the head's rotation when it turned;
  - the entity data (flags, pose, the bed it sleeps in, freezing and air,
    item use, health, absorption and its attribute, shoulder parrots) and the equipment that
    changed.

  Observers spawn the player from its row (`view/5`): at the tracker's base,
  with all of its data and equipment.
  """
  alias Valimc.Data.Grid
  import Bitwise

  alias Valimc.Living.{Attributes, PlayerBody}
  alias Valimc.Protocol.{EntityPackets, Packets}

  defstruct [
    :base,
    :yaw,
    :pitch,
    :head,
    :on_ground,
    :data,
    :equipment,
    # Its data and equipment as packets, for who starts seeing it (`shown/1`).
    :shown,
    # Unique per tracker: a new one (a new host) resyncs its observers; the
    # generation orders two groups publishing the player during a handoff.
    :incarnation,
    # Whether it rode a vehicle when last sent (`wasRiding`, VMC-046a2).
    riding: false,
    # The velocity last sent, of a glider (VMC-046e).
    velocity: {0.0, 0.0, 0.0},
    tick: 0,
    teleport_delay: 0
  ]

  @interval 2
  @tolerance 7.62939453125e-6
  @death_ticks 20

  def new(player) do
    %__MODULE__{
      base: position(player),
      yaw: angle(player.yaw),
      pitch: angle(player.pitch),
      head: angle(player.yaw),
      on_ground: on_ground(player),
      data: data(player),
      equipment: Map.get(player, :equipment, %{}),
      shown: shown(player),
      incarnation: System.unique_integer([:positive, :monotonic])
    }
  end

  @doc "One tick of `player`: `{tracker, packets}`."
  def tick(tracker, player) do
    data = data(player)
    equipment = Map.get(player, :equipment, %{})

    if rem(tracker.tick, @interval) == 0 or data != tracker.data or
         equipment != tracker.equipment do
      {tracker, motion} = motion(tracker, player)
      {tracker, move} = move(%{tracker | teleport_delay: tracker.teleport_delay + 1}, player)
      head = angle(player.yaw)
      turn = if abs(head - tracker.head) >= 1, do: [rotate_head(player.entity_id, head)], else: []

      packets =
        motion ++
          move ++
          turn ++
          data_packets(player, tracker.data, data) ++
          Enum.map(Valimc.Player.Packets.player_equipment(player, tracker.equipment), &binary/1)

      shown =
        if data == tracker.data and equipment == tracker.equipment,
          do: tracker.shown,
          else: shown(player)

      {%{
         tracker
         | head: head,
           data: data,
           equipment: equipment,
           shown: shown,
           tick: tracker.tick + 1
       }, packets}
    else
      {%{tracker | tick: tracker.tick + 1}, []}
    end
  end

  # A glider's velocity goes along with it (`ServerEntity.sendChanges`).
  defp motion(%{velocity: sent} = tracker, %{motion: %{velocity: velocity}} = player) do
    changed = distance_sq(velocity, sent)

    if Valimc.Player.Gliding.gliding?(player) and
         (changed > 1.0e-7 or (changed > 0.0 and velocity == {0.0, 0.0, 0.0})) do
      {%{tracker | velocity: velocity},
       [binary(EntityPackets.motion(player.entity_id, velocity))]}
    else
      {tracker, []}
    end
  end

  defp motion(tracker, _player), do: {tracker, []}

  # A passenger's vehicle moves it: observers are sent only its rotation.
  defp move(tracker, %{vehicle: %{}} = player) do
    {yaw, pitch} = {angle(player.yaw), angle(player.pitch)}
    turned = abs(yaw - tracker.yaw) >= 1 or abs(pitch - tracker.pitch) >= 1
    tracker = %{tracker | base: position(player), yaw: yaw, pitch: pitch, riding: true}

    if turned do
      rotate = EntityPackets.rotate(player.entity_id, yaw, pitch, on_ground(player))
      {tracker, [binary(rotate)]}
    else
      {tracker, []}
    end
  end

  defp move(tracker, player) do
    position = position(player)
    {yaw, pitch} = {angle(player.yaw), angle(player.pitch)}
    on_ground = on_ground(player)
    delta = delta(tracker.base, position)
    moved = distance_sq(position, tracker.base) >= @tolerance or rem(tracker.tick, 60) == 0
    turned = abs(yaw - tracker.yaw) >= 1 or abs(pitch - tracker.pitch) >= 1
    id = player.entity_id

    cond do
      tracker.teleport_delay > 400 or tracker.on_ground != on_ground or tracker.riding or
          not short?(delta) ->
        sync =
          EntityPackets.position(%{
            entity_id: id,
            x: player.x,
            y: player.y,
            z: player.z,
            yaw: player.yaw,
            pitch: player.pitch,
            on_ground: on_ground
          })

        {%{
           tracker
           | base: position,
             yaw: yaw,
             pitch: pitch,
             head: yaw,
             on_ground: on_ground,
             riding: false,
             teleport_delay: 0
         }, [binary(sync)]}

      moved and turned ->
        {%{tracker | base: position, yaw: yaw, pitch: pitch},
         [binary(EntityPackets.move_rotate(id, delta, yaw, pitch, on_ground))]}

      moved ->
        {%{tracker | base: position}, [binary(EntityPackets.move(id, delta, on_ground))]}

      turned ->
        {%{tracker | yaw: yaw, pitch: pitch},
         [binary(EntityPackets.rotate(id, yaw, pitch, on_ground))]}

      true ->
        {tracker, []}
    end
  end

  @doc """
  The row observers read of `player` (none for a body past its death
  animation or a player in the credits): the spawn at the tracker's base and
  everything the player shows. `connection` is the player's address, `epoch`
  its section's and `generation` its host's. The packet that spawns it is made
  by who starts to see it (`Valimc.Entity.Observer`).
  """
  def view(tracker, player, connection, epoch, generation) do
    health = player.living.health

    if Map.get(player, :won_game, false) or
         (health.value <= 0 and health.death_ticks >= @death_ticks) do
      nil
    else
      vehicle = Map.get(player, :vehicle)
      # Its row lies in the section that publishes it: where it stands (its
      # base may be a tick behind, over the border) or with its vehicle.
      {cx, _, cz} = if vehicle, do: vehicle.position, else: position(player)

      %{
        kind: :player,
        name: player.name,
        pose: Map.get(player, :pose, :standing),
        scale: PlayerBody.scale(player),
        alive: health.value > 0,
        entity_id: player.entity_id,
        uuid: player.uuid,
        pid: connection,
        epoch: epoch,
        ownership_generation: generation,
        tracker: tracker.incarnation,
        chunk: Grid.chunk_key(cx, cz),
        vehicle: vehicle && vehicle.id,
        at: {player.x, player.y, player.z},
        base: tracker.base,
        yaw: player.yaw,
        pitch: player.pitch,
        velocity: player.motion.velocity,
        on_ground: tracker.on_ground,
        spectator: player.game_mode.current == :spectator,
        # Through another's eyes a spectator is shown to nobody (VMC-016b2).
        away: Map.get(player, :camera) != nil,
        metadata: tracker.shown
      }
    end
  end

  # Everything an observer that starts tracking the player needs. It follows
  # from what `data/1` and the equipment say.
  defp shown(player) do
    packets =
      [
        Valimc.Player.Packets.player_flags(player),
        Valimc.Player.Packets.player_pose(player),
        Valimc.Player.Packets.player_environment(player),
        Valimc.Player.Packets.player_use(player),
        Valimc.Player.Packets.player_health(player),
        Valimc.Player.Packets.player_absorption(player),
        absorption_attribute(player)
      ] ++
        if(player.living.effects != %{},
          do: [Valimc.Player.Packets.player_effect_particles(player)],
          else: []
        ) ++
        if(Valimc.Player.Packets.sleeping_pos(player),
          do: [Valimc.Player.Packets.player_sleeping_pos(player)],
          else: []
        ) ++
        if(Valimc.Player.Shoulders.variants(player) != {nil, nil},
          do: [Valimc.Player.Packets.player_shoulders(player)],
          else: []
        ) ++
        if(model(player) != {0, false},
          do: [Valimc.Player.Packets.player_model(player)],
          else: []
        ) ++
        if(Valimc.Player.Lodged.counts(player) != {0, 0},
          do: [Valimc.Player.Packets.player_lodged(player)],
          else: []
        ) ++
        if(PlayerBody.scale(player) != 1.0, do: [scale_attribute(player)], else: []) ++
        Valimc.Player.Packets.player_equipment(player)

    Enum.map(packets, &binary/1)
  end

  defp data(player) do
    living = player.living

    {Valimc.Player.Packets.shared_flags(player), Map.get(player, :pose, :standing),
     {living.freezing.frozen_ticks, living.air_supply}, Map.get(player, :use_flags, 0),
     living.health.value, living.absorption, Attributes.absorption_level(living.effects),
     Valimc.Player.Packets.sleeping_pos(player), Valimc.Living.Effects.particles(living.effects),
     Valimc.Player.Shoulders.variants(player), Valimc.Player.Lodged.counts(player), model(player),
     PlayerBody.scale(player)}
  end

  defp model(player), do: {player.skin_parts, player.left_handed}

  defp data_packets(_player, same, same), do: []

  defp data_packets(player, old, new) do
    [
      {0, &Valimc.Player.Packets.player_flags/1},
      {1, &Valimc.Player.Packets.player_pose/1},
      {2, &Valimc.Player.Packets.player_environment/1},
      {3, &Valimc.Player.Packets.player_use/1},
      {4, &Valimc.Player.Packets.player_health/1},
      {5, &Valimc.Player.Packets.player_absorption/1},
      {6, &absorption_attribute/1},
      {7, &Valimc.Player.Packets.player_sleeping_pos/1},
      {8, &Valimc.Player.Packets.player_effect_particles/1},
      {9, &Valimc.Player.Packets.player_shoulders/1},
      {10, &Valimc.Player.Packets.player_lodged/1},
      {11, &Valimc.Player.Packets.player_model/1},
      {12, &scale_attribute/1}
    ]
    |> Enum.filter(fn {index, _} -> elem(old, index) != elem(new, index) end)
    |> Enum.map(fn {_, packet} -> binary(packet.(player)) end)
  end

  defp absorption_attribute(player) do
    {:ok, derived} =
      Attributes.absorption(player.living.effects, 0.0, Valimc.Living.attributes(player.living))

    Packets.attribute(player.entity_id, derived.attribute)
  end

  defp scale_attribute(player) do
    {:ok, derived} =
      Attributes.effect_attribute(
        %{},
        "minecraft:scale",
        1.0,
        Valimc.Living.attributes(player.living)
      )

    Packets.attribute(player.entity_id, derived.attribute)
  end

  defp rotate_head(id, head), do: binary(EntityPackets.rotate_head(id, head))

  defp position(player), do: {player.x, player.y, player.z}

  defp on_ground(player) do
    case player do
      %{motion: %{on_ground: on_ground}} when is_boolean(on_ground) -> on_ground
      _ -> false
    end
  end

  defp short?({x, y, z})
       when x in -32768..32767 and y in -32768..32767 and z in -32768..32767,
       do: true

  defp short?(_delta), do: false

  defp delta({x0, y0, z0}, {x1, y1, z1}),
    do:
      {round(x1 * 4096) - round(x0 * 4096), round(y1 * 4096) - round(y0 * 4096),
       round(z1 * 4096) - round(z0 * 4096)}

  defp distance_sq({x0, y0, z0}, {x1, y1, z1}),
    do: (x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0) + (z1 - z0) * (z1 - z0)

  defp angle(value), do: round(value * 256 / 360) &&& 255

  defp binary({id, payload}), do: {id, IO.iodata_to_binary(payload)}
end
