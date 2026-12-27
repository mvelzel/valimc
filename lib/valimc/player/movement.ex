defmodule Valimc.Player.Movement do
  @moduledoc """
  Player movement in the player's session: input, position and motion
  validation, pose sampling, kinetics and movement attributes (VMC-069).
  A move packet is validated synchronously against published snapshots by
  the physics kernel (VMC-077l): accepted, or corrected by a teleport.
  """

  alias Valimc.Protocol.{ClientTick, Packets}
  alias Valimc.Living.Attributes
  import Bitwise, only: [&&&: 2]

  import Valimc.Protocol.Codec,
    only: [send_packets: 2, reject: 2]

  alias Valimc.Data.Metrics

  alias Valimc.Player.{
    Gliding,
    Dust,
    Honey,
    PlayerList,
    Input,
    Motion,
    MotionQuery,
    PoseQuery,
    Riding,
    Statistics,
    Steps
  }

  def update_player_input(state, input) do
    if input == state.player.input do
      state
    else
      player = sprinting(%{state.player | input: input}, state.player.input)
      PlayerList.update(state.connection, player)
      publish_movement_speed(%{state | player: player})
    end
  end

  # `setSprinting` gives its modifier anew, though a command took it away.
  defp sprinting(%{living: living} = player, before) do
    if Attributes.sprinting?(player.input.shared_flags) and
         not Attributes.sprinting?(before.shared_flags) do
      given = [{"minecraft:movement_speed", elem(Attributes.sprint(), 0)}]
      own = Valimc.Living.OwnAttributes.renew(living.attributes, given)
      %{player | living: %{living | attributes: own}}
    else
      player
    end
  end

  @doc false
  def publish_movement_speed(state) do
    effects = state.player.living.effects
    sprint = Attributes.sprinting?(state.player.input.shared_flags)
    own = Valimc.Living.attributes(state.player.living)
    frost = frost(state.player)

    signature =
      {Attributes.movement_signature(effects, sprint), frost, own["minecraft:movement_speed"]}

    if signature == state.movement_speed_view do
      state
    else
      {:ok, derived} = Attributes.movement_speed(effects, sprint, own)
      {id, base, modifiers} = derived.attribute

      send_packets(state, [
        Packets.attribute(state.player.entity_id, {id, base, modifiers ++ frost})
      ])

      %{state | movement_speed_view: signature}
    end
  end

  @doc "What the cold takes off the player's speed, while they stand on something or in the snow."
  def frost(%{living: %{freezing: cold}, motion: motion}),
    do: Valimc.Living.Freezing.modifiers(cold, motion.on_ground or cold.powder_snow)

  @doc false
  def publish_jump_boost(state) do
    %{effects: effects} = living = state.player.living
    own = Valimc.Living.attributes(living)
    view = {Attributes.jump_boost_level(effects), own["minecraft:safe_fall_distance"]}

    if view == state.jump_boost_view do
      state
    else
      {:ok, derived} = Attributes.jump_boost(effects, own)
      send_packets(state, [Packets.attribute(state.player.entity_id, derived.attribute)])
      %{state | jump_boost_view: view}
    end
  end

  @doc false
  def publish_absorption(state) do
    living = state.player.living
    own = Valimc.Living.attributes(living)

    view =
      {{Attributes.absorption_level(living.effects), own["minecraft:max_absorption"]},
       living.absorption}

    if view == state.absorption_view do
      state
    else
      previous = state.absorption_view
      {:ok, derived} = Attributes.absorption(living.effects, 0.0, own)

      packets =
        if previous == nil or elem(previous, 0) != elem(view, 0),
          do: [Packets.attribute(state.player.entity_id, derived.attribute)],
          else: []

      packets =
        if previous == nil or elem(previous, 1) != elem(view, 1),
          do: packets ++ [Valimc.Player.Packets.player_absorption(state.player)],
          else: packets

      PlayerList.update(state.connection, state.player)
      send_packets(state, packets)
      %{state | absorption_view: view}
    end
  end

  def admit_position(state) do
    case ClientTick.position(state.client_tick) do
      {:ok, frame} -> %{state | client_tick: frame}
      {:error, :duplicate_position} -> reject(state, "Invalid player movement")
    end
  end

  def move(%{teleport_pending: true} = state, _, _), do: state

  # A sleeper does not move (VMC-040a, `handleMovePlayer`): a packet more
  # than a block from it is sent back.
  def move(%{player: %{sleeping: %{}} = player} = state, changes, _flags) do
    moved =
      Enum.sum(
        for axis <- [:x, :y, :z],
            Map.has_key?(changes, axis),
            do: :math.pow(Map.fetch!(changes, axis) - Map.fetch!(player, axis), 2)
      )

    if moved > 1.0, do: relocate(state, player, false), else: state
  end

  # A passenger only turns (VMC-046a2, `handleMovePlayer`): its seat is its
  # place.
  def move(%{player: %{vehicle: %{}}} = state, changes, _flags) do
    player = Map.merge(state.player, Map.take(changes, [:yaw, :pitch]))

    if not Valimc.Player.State.valid_pose?(player),
      do: reject(state, "Position outside world bounds")

    PlayerList.update(state.connection, player)
    %{state | player: player}
  end

  def move(state, changes, flags) do
    player = Map.merge(state.player, changes)

    if not Valimc.Player.State.valid_pose?(player),
      do: reject(state, "Position outside world bounds")

    state = count_motion_packet(state)
    rotation = Map.take(changes, [:yaw, :pitch])
    rotated = Map.merge(state.player, rotation)
    PlayerList.update(state.connection, rotated)
    state = %{state | player: rotated}

    if Map.has_key?(changes, :x) or ((flags &&& 1) != 0 and Motion.distance(player) > 0) do
      %{first: first, packets: count} = state.motion_window
      position = Map.take(player, [:x, :y, :z])

      distance =
        Enum.sum(
          for axis <- [:x, :y, :z],
              do: :math.pow(Map.fetch!(position, axis) - Map.fetch!(first, axis), 2)
        )

      gliding = Gliding.gliding?(state.player)
      allowance = if(gliding, do: 300.0, else: 100.0) * if(count > 5, do: 1, else: count)

      {vx, vy, vz} = state.player.motion.velocity

      cond do
        # "moved too quickly", unless `player_movement_check` is off (VMC-006d).
        distance - (vx * vx + vy * vy + vz * vz) > allowance and movement_checked?(gliding) ->
          correct_motion(state, :movement_speed_corrections)

        state.life_stage != :alive ->
          state

        true ->
          validate(state, position, flags)
      end
    else
      motion =
        Motion.accept(state.player.motion, {0.0, 0.0, 0.0}, flags, player.abilities.flying)

      player = %{state.player | motion: motion}
      PlayerList.update(state.connection, player)
      %{state | player: player}
    end
  end

  # Vanilla measures "moved too quickly" from the position at the start of the
  # server tick over the move packets since then. Here the window is the
  # client's own tick (it ends with `client_tick_end` and holds at most one
  # position), so a server that applies several ticks' packets together never
  # reads them as one fast move.
  def count_motion_packet(state) do
    window =
      case state.motion_window do
        %{} = window -> %{window | packets: window.packets + 1}
        nil -> %{packets: 1, first: Map.take(state.player, [:x, :y, :z])}
      end

    %{state | motion_window: window}
  end

  # Vanilla's rules (`handleMovePlayer`): a move into a new collision is
  # corrected, and so is one that "moved wrongly" from a clear box; a move the
  # kernel cannot read (chunks not loaded) is corrected too, except a
  # spectator's: it reads them as air, as vanilla's noPhysics accepts it.
  defp validate(state, position, flags) do
    case MotionQuery.run(state.player, position, flags) do
      {:ok, %{accepted: true} = result} ->
        Metrics.add(:movement_validations)
        accept(state, position, result)

      # Without the movement checks only a new collision corrects a move.
      {:ok, %{accepted_unchecked: true} = result} ->
        if movement_checked?(Gliding.gliding?(state.player)) and
             not Valimc.Player.Impulse.grace?(state.player) do
          correct_motion(state, :movement_collision_corrections)
        else
          Metrics.add(:movement_validations)
          accept(state, position, result)
        end

      {:ok, %{accepted: false}} ->
        correct_motion(state, :movement_collision_corrections)

      {:error, _reason} ->
        correct_motion(state, :movement_geometry_corrections)
    end
  end

  defp accept(state, position, result) do
    if result.jumped, do: Statistics.award(state.player.uuid, :jump)

    with {way, centimetres} <- result.travelled,
         do: Statistics.award(state.player.uuid, way, centimetres)

    # The kernel accepted the packet's movement and flags into the motion.
    player =
      state.player
      |> Map.merge(position)
      |> Map.put(:pose, result.pose)
      |> Map.put(:motion, result.motion)
      |> Valimc.Player.Noise.moved(state.player)

    if result.pose != state.player.pose,
      do: send_packets(state, [Valimc.Player.Packets.player_pose(player)])

    next =
      %{state | player: player, pose_checked: nil}
      |> Steps.play(result.kinetics.packet, :move)
      |> Valimc.Player.Vitals.apply_movement_exhaustion(result.exhaustion)
      |> apply_kinetic_tick(
        result.ticked,
        result.kinetics.tick,
        result.kinetics.packet.bounced
      )
      |> Gliding.tick(result.kinetics.tick)
      |> Honey.slide(result.kinetics.tick)
      |> Dust.bubble(result.kinetics.tick)
      |> Valimc.Player.Vitals.observe_environment(
        result.powder_snow,
        result.submerged,
        result.eye_water,
        result.kinetics.tick
      )
      |> monitor_pose_sources(result.sources)
      |> Honey.land(Map.get(result, :landed))
      |> Dust.land(Map.get(result, :landed), state.player.motion.fall_distance)
      |> Valimc.Player.Vitals.apply_landing(result.landing)
      |> Valimc.Player.Trampling.land(Map.get(result, :landed), result.view)

    player =
      next.player |> Valimc.Player.Impulse.moved() |> Valimc.Player.Vitals.climbed(result.view)

    dy = position.y - state.player.y
    rested = state.player.motion.physical_ground
    next = Valimc.Player.Floating.moved(%{next | player: player}, dy, rested)
    if next.life_stage == :alive, do: %{next | pose_checked: pose_checked(next)}, else: next
  end

  # `shouldCheckPlayerMovement`: the `player_movement_check` game rule, and a
  # glider's own.
  defp movement_checked?(gliding) do
    Valimc.World.GameRules.get(:player_movement_check) and
      (not gliding or Valimc.World.GameRules.get(:elytra_movement_check))
  end

  def correct_motion(state, metric) do
    Metrics.add(metric)
    player = %{state.player | motion: Motion.corrected(state.player.motion)}
    # No teleport: who floats goes on floating.
    %{relocate(state, player, false) | floating: state.floating}
  end

  @doc false
  # Move the player to `player`'s pose with a teleport the client confirms;
  # `delta` is the movement the packet hands the client (a portal keeps the
  # entering velocity, VMC-026b).
  def relocate(state, player, reset_motion \\ true, delta \\ {0.0, 0.0, 0.0}) do
    {state, player} = Riding.leave(state, player)
    state = Valimc.Player.Mining.cancel_mining(state)
    state = Valimc.Player.Menus.close(state)

    # Whether it touched water it still knows: put into water, it splashes.
    player =
      if reset_motion,
        do: %{player | motion: %Motion{wet: player.motion.wet}},
        else: player

    place(state, player, delta)
  end

  @doc """
  Put the player at `player`'s place and nothing more, with a teleport its
  client confirms, which hands it `delta` as its movement or, `:keep`,
  leaves it its rotation and stops it (VMC-046a2: getting on and off);
  `{:by, from, relative}` moves it from the pose `from` by `relative`
  (`Packets.teleport_by/4`).
  """
  def place(state, player, delta) do
    teleport = if state.teleport == 2_147_483_647, do: 0, else: state.teleport + 1

    send_packets(state, [
      case delta do
        :keep -> Packets.move_player(player, teleport)
        {:by, from, relative} -> Packets.teleport_by(player, from, teleport, relative)
        delta -> Packets.teleport(player, teleport, delta)
      end
    ])

    PlayerList.update(state.connection, player)

    # The connection's view follows the new pose (`Valimc.Net.Link`).
    %{
      state
      | player: player,
        # A teleport is no movement through portals (VMC-026c): contact starts anew.
        portal: Map.get(state, :portal) && %{state.portal | last: nil},
        teleport: teleport,
        teleport_pending: true,
        login_velocity_pending: false,
        motion_window: nil,
        floating: Valimc.Player.Floating.none(),
        pose_checked: nil,
        pose_generation: state.pose_generation + 1
    }
  end

  defp pose_checked(state), do: {PoseQuery.checked(state.player), state.pose_generation}

  @doc "Whether the player's pose was sampled where and as it is now."
  def pose_current?(%{pose_checked: {checked, generation}, pose_generation: generation} = state),
    do: PoseQuery.current?(checked, state.player)

  def pose_current?(_state), do: false

  @doc """
  The pose, fluid, powder snow and kinetics of a resting or ticking player,
  sampled synchronously when its signature changed or a simulation is due
  and it is in an environment that keeps acting on it.
  """
  # A sleeper keeps its sleeping pose (VMC-040a).
  def sample_pose(%{player: %{sleeping: %{}}} = state), do: state

  # A passenger sits as it is and does not move by itself (VMC-046a2); what
  # surrounds it still acts on it.
  def sample_pose(
        %{player: %{vehicle: %{}} = player, life_stage: :alive, teleport_pending: false} = state
      ) do
    with true <- Input.loaded?(player.input),
         true <- state.simulation_due or not pose_current?(state),
         {:ok, result} <- PoseQuery.run(player) do
      state =
        state
        |> Gliding.tick(result.kinetics)
        |> Valimc.Player.Vitals.observe_environment(
          result.powder_snow,
          result.submerged,
          result.eye_water,
          result.kinetics
        )
        |> monitor_pose_sources(result.sources)

      if state.life_stage == :alive,
        do: Riding.dive(%{state | pose_checked: pose_checked(state)}, result.eye_water),
        else: state
    else
      _ -> state
    end
  end

  def sample_pose(%{life_stage: :alive, teleport_pending: false} = state) do
    active =
      state.simulation_due and
        (Valimc.Living.environment_active?(state.player.living) or state.fire_damage_due or
           state.fire_contacts_active or not state.player.motion.settled)

    if Input.loaded?(state.player.input) and (active or not pose_current?(state)) do
      case PoseQuery.run(state.player) do
        {:ok, result} -> apply_pose(state, result)
        {:error, _} -> state
      end
    else
      state
    end
  end

  def sample_pose(state), do: state

  defp apply_pose(state, result) do
    player = %{
      state.player
      | pose: result.pose,
        motion: %{state.player.motion | swimming: result.swimming}
    }

    if result.pose != state.player.pose,
      do: send_packets(state, [Valimc.Player.Packets.player_pose(player)])

    state =
      %{state | player: player}
      |> apply_kinetic_tick(result.ticked, result.kinetics, false)
      |> Gliding.tick(result.kinetics)
      |> Honey.slide(result.kinetics)
      |> Dust.bubble(result.kinetics)
      |> Valimc.Player.Vitals.observe_environment(
        result.powder_snow,
        result.submerged,
        result.eye_water,
        result.kinetics
      )
      |> monitor_pose_sources(result.sources)

    if state.life_stage == :alive,
      do: %{state | pose_checked: pose_checked(state)},
      else: state
  end

  # The motion after the server's tick replaces the player's when a tick is
  # due; otherwise only the packet's restitution counts.
  def apply_kinetic_tick(state, ticked, tick, packet_bounce) do
    {state, bounced} =
      if state.simulation_due do
        Metrics.add(:player_physics_ticks)
        state = %{state | player: %{state.player | motion: ticked}}
        {Steps.play(state, tick, :tick), [packet_bounce, tick.bounced]}
      else
        {state, [packet_bounce]}
      end

    bounced = Enum.filter(bounced, & &1)
    Enum.each(bounced, &Dust.bounce(state, &1))

    # Native restitution marks syncPosition, not syncVelocity. The controlling
    # client already simulates contact; a forecast impulse here bounces it before
    # reaching the block and can suppress the actual landing packet/damage.
    if bounced != [] do
      player = state.player
      packet = Valimc.Protocol.EntityPackets.motion(player.entity_id, player.motion.velocity)
      broadcast_player_packet(state, packet)
    else
      state
    end
  end

  def send_velocity(state, velocity) do
    packet = Valimc.Protocol.EntityPackets.motion(state.player.entity_id, velocity)
    send_packets(state, [packet])

    broadcast_player_packet(state, packet)
  end

  # Frame (and compress) once; peers share the refc binary and only encrypt it.
  @doc false
  def broadcast_player_packet(state, packet) do
    framed = {state.threshold, IO.iodata_to_binary(Packets.frame(packet, state.threshold))}

    Valimc.World.Outbox.around(
      state.player,
      {:player_packet, state.connection, state.player.entity_id, packet, framed}
    )

    state
  end

  # The session's own group needs no watching: it goes down with it.
  def monitor_pose_sources(state, sources) do
    case Enum.reject(sources, fn {pid, _} -> pid == self() end) do
      [] when state.pose_sources == %{} -> state
      sources -> watch_pose_sources(state, sources)
    end
  end

  defp watch_pose_sources(state, sources) do
    owners = MapSet.new(sources)

    retained =
      Map.filter(state.pose_sources, fn {ref, owner} ->
        if MapSet.member?(owners, owner) do
          true
        else
          Process.demonitor(ref, [:flush])
          false
        end
      end)

    existing = MapSet.new(Map.values(retained))

    sources =
      Enum.reduce(MapSet.difference(owners, existing), retained, fn {pid, _} = owner, acc ->
        Map.put(acc, Process.monitor(pid), owner)
      end)

    %{state | pose_sources: sources}
  end
end
