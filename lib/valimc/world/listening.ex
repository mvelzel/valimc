defmodule Valimc.World.Listening do
  @moduledoc """
  A group's listeners at the end of its tick (VMC-051e), after its sections,
  as vanilla's block entities tick last. What was heard since goes to those
  who heard it (`Valimc.World.GameEvents.take/0`); then every block of sculk
  with something to do ticks (`Valimc.World.Section.Sculk`), and what that
  raises is heard before the next one ticks. A block at rest is not visited.

  A group runs this over all its sections, so sensors, shriekers and catalysts
  work across their borders. Nothing is heard past the group's edge, where no
  listener can be: groups keep at least 25 chunks between their loaded ones.

  Shriekers are the group's too, since a warning counts for every player near
  (`Valimc.Player.Warnings`). `ops` are the group's own ways into a section:
  `enter.(state, key)` its state as its code runs, `within.(state, key, fun)`
  a change of it.
  """
  import Bitwise, only: [<<<: 2]
  alias Valimc.Data.{EffectTypes, Grid}
  alias Valimc.Player.{Advancements, Host, Warnings}
  alias Valimc.Protocol.CombatPackets

  alias Valimc.World.{
    Clock,
    GameEvents,
    GameRules,
    NearSpawner,
    RegionData,
    Tickets,
    Vibrations
  }

  alias Valimc.World.Section.Sculk

  @darkness {:afflict, EffectTypes.id("darkness"), {260, 0, false, false, false}, 200}
  @replies %{
    1 => "minecraft:entity.warden.nearby_close",
    2 => "minecraft:entity.warden.nearby_closer",
    3 => "minecraft:entity.warden.nearby_closest",
    4 => "minecraft:entity.warden.listening_angry"
  }

  @doc """
  What happened since the last tick, mostly the players' doing, heard as the
  world was then: before the tick changes it.
  """
  def before(state, ops) do
    if GameEvents.waiting?(),
      do: state |> sync() |> steps(ops) |> hear(ops),
      else: state
  end

  @doc "The listeners' part of tick `now`."
  def tick(state, now, ops) do
    state = state |> sync() |> charges(ops) |> steps(ops) |> hear(ops)

    work =
      for {key, %{resource: %{sculk: %{busy: busy}}}} <- state.sections,
          MapSet.size(busy) > 0,
          do: key

    state =
      for(key <- Enum.sort(work), position <- busy(state, key), do: {key, position})
      |> Enum.reduce(state, fn {key, position}, acc -> run(acc, key, position, now, ops) end)

    state = answer(state, ops)
    Enum.reduce(work, state, fn key, acc -> save(acc, key, now, ops) end)
  end

  defp busy(state, key), do: Enum.sort(state.sections[key].resource.sculk.busy)

  # Each section's sculk as its block entities have it, in the group's index.
  defp sync(state) do
    Enum.reduce(state.sections, state, fn {key, %{resource: resource}}, acc ->
      synced = Sculk.sync(resource)
      :ok = GameEvents.section(key, synced.sculk.ears)
      if synced === resource, do: acc, else: put(acc, key, synced)
    end)
  end

  # Only its sculk changed: nothing another section or the log reads.
  defp put(state, key, resource),
    do: %{state | sections: Map.update!(state.sections, key, &%{&1 | resource: resource})}

  defp sculk(state, key, sculk),
    do: put(state, key, %{state.sections[key].resource | sculk: sculk})

  defp block(state, key, position), do: state.sections[key].resource.sculk.blocks[position]

  # What players left behind as they died near a catalyst.
  defp charges(state, ops) do
    Enum.reduce(GameEvents.take_charges(), state, fn {{key, position}, at, charge}, acc ->
      if is_map_key(acc.sections, key),
        do: ops.within.(acc, key, &Sculk.bloom(&1, position, at, charge)),
        else: acc
    end)
  end

  defp steps(state, ops) do
    Enum.reduce(GameEvents.take_steps(), state, fn {key, position, source, at, now}, acc ->
      with %{^key => _} <- acc.sections do
        case Sculk.step(ops.enter.(acc, key), position, source, at, now) do
          :shrieker -> shriek(acc, key, position, source, ops)
          entered -> sculk(acc, key, entered.sculk)
        end
      else
        _ -> acc
      end
    end)
  end

  @doc "What was heard goes to those who heard it."
  def hear(state, ops) do
    Enum.reduce(GameEvents.take(), state, fn heard, acc ->
      Enum.reduce(heard.by, acc, &offer(&2, &1, heard, ops))
    end)
  end

  defp offer(state, {key, position}, heard, ops) when is_map_key(state.sections, key) do
    case Sculk.hear(ops.enter.(state, key), position, heard) do
      {:avoided, _} ->
        # A player's own sneaking alone counts (`canTriggerAvoidVibration`).
        %{source: %{uuid: uuid, player: player}} = heard
        if uuid == player, do: Advancements.trigger(player, :avoid_vibration)
        state

      entered ->
        sculk(state, key, entered.sculk)
    end
  end

  # No block's: whoever listens there asks for it (`GameEvents.heard/1`).
  defp offer(state, ref, heard, _ops) do
    GameEvents.pass(ref, heard)
    state
  end

  defp run(state, key, position, now, ops) do
    resource = state.sections[key].resource
    block = resource.sculk.blocks[position]

    cond do
      block == nil or not Sculk.simulated?(resource, position) ->
        state

      block.kind == :catalyst ->
        ops.within.(state, key, &Sculk.spread(&1, position))

      true ->
        {ear, started, received} = Vibrations.advance(block.ear, now)
        if started, do: Sculk.show(resource, position, started)

        state =
          if ear == block.ear,
            do: state,
            else: put(state, key, Sculk.put(resource, position, %{block | ear: ear}))

        if received && around?(state, position),
          do: state |> receive(key, position, received, ops) |> hear(ops),
          else: state
    end
  end

  # `areAdjacentChunksTicking`.
  defp around?(state, {x, _, z}) do
    {cx, cz} = Grid.chunk_key(x, z)

    Enum.all?(for(dx <- -1..1, dz <- -1..1, do: {cx + dx, cz + dz}), fn chunk ->
      case state.sections[Grid.region_key(chunk)] do
        %{resource: %{tickets: tickets}} -> Tickets.simulated?(tickets, chunk)
        nil -> false
      end
    end)
  end

  defp receive(state, key, position, vibration, ops) do
    case block(state, key, position) do
      %{kind: :shrieker} = block ->
        resource = state.sections[key].resource
        heard = %{block | ear: Vibrations.received(block.ear)}
        state = put(state, key, Sculk.put(resource, position, heard))
        shriek(state, key, position, vibration.source, ops)

      _ ->
        {entered, clicked} = Sculk.sense(ops.enter.(state, key), position, vibration)
        state = ops.within.(state, key, fn _ -> entered end)

        if clicked do
          frequency = block(state, key, position).frequency
          {event, pitch} = Valimc.Data.GameEvents.resonance(frequency)

          for {at, block} <- Sculk.resonators(ops.enter.(state, key), position) do
            GameEvents.emit_at(event, at, vibration.source, block)
            sound(state, at, "minecraft:block.amethyst_block.resonate", "block", 1.0, pitch)
          end

          GameEvents.emit_at(:sculk_sensor_tendrils_clicking, position, vibration.source)
        end

        state
    end
  end

  ## Shriekers

  # `SculkShriekerBlockEntity.tryShriek`: only a player's doing makes one shriek.
  defp shriek(state, key, position, source, ops) do
    with %{player: uuid} when uuid != nil <- source,
         %{} <- state.players[uuid],
         {:ok, summons} <- Sculk.silent(state.sections[key].resource, position),
         {:ok, state, warning} <- warn(state, position, uuid, summons and warns?()) do
      state =
        ops.within.(state, key, fn entered ->
          block = entered.sculk.blocks[position]

          {entered, _} =
            Sculk.shriek(Sculk.put(entered, position, %{block | warning: warning}), position)

          entered
        end)

      GameEvents.emit_at(:shriek, position, source)
      state
    else
      _ -> state
    end
  end

  # `canRespond`, but for its state.
  defp warns? do
    {difficulty, _} = Clock.difficulty()
    difficulty.level != 0 and GameRules.get(:spawn_wardens)
  end

  defp warn(state, _position, _uuid, false), do: {:ok, state, 0}

  # `WardenSpawnTracker.tryWarn`: whoever is near shares the warning.
  defp warn(state, position, uuid, true) do
    {cx, cy, cz} = Sculk.centre(position)

    near =
      for {id, %{session: %{player: player} = session}} <- state.players,
          player.dimension == state.dimension,
          id == uuid or
            (session.life_stage == :alive and player.game_mode.current != :spectator and
               distance(player, {cx, cy, cz}) < 256.0),
          do: id

    with [_ | _] <- near,
         warnings = for(id <- near, do: Warnings.of(state.players[id].session.player)),
         %{level: level} = shared <- Warnings.warn(warnings) do
      players =
        Enum.reduce(near, state.players, fn id, players ->
          Map.update!(players, id, fn %{session: session} = entry ->
            %{entry | session: %{session | player: Warnings.put(session.player, shared)}}
          end)
        end)

      {:ok, %{state | players: players}, level}
    else
      _ -> :refused
    end
  end

  # `SculkShriekerBlockEntity.tryRespond`, of the shriekers that stopped.
  defp answer(state, ops) do
    for(
      {key, %{resource: %{sculk: %{stopped: [_ | _] = stopped}}}} <- state.sections,
      do: {key, stopped}
    )
    |> Enum.sort()
    |> Enum.reduce(state, fn {key, stopped}, acc ->
      acc = sculk(acc, key, %{acc.sections[key].resource.sculk | stopped: []})

      for {position, true, warning} <- Enum.reverse(stopped), warns?(), reduce: acc do
        acc ->
          acc =
            with true <- warning >= 4,
                 %{x: x, z: z} = warden <- NearSpawner.summon(acc, "minecraft:warden", position),
                 key = Grid.region_key(Grid.chunk_key(floor(x), floor(z))),
                 true <- is_map_key(acc.sections, key) do
              ops.within.(acc, key, &RegionData.spawned(&1, [warden], [], []))
            else
              _ ->
                reply(acc, position, warning)
                acc
            end

          darken(acc, Sculk.centre(position), 40)
      end
    end)
  end

  defp reply(state, {x, y, z}, warning) do
    near = fn at -> at + :rand.uniform(21) - 11 end
    at = {near.(x) * 1.0, near.(y) * 1.0, near.(z) * 1.0}
    packet = heard_sound(Map.fetch!(@replies, warning), "hostile", at, 5.0, 1.0)
    publish(state, at, 80.0, packet)
  end

  @doc """
  Darkness for the survival and adventure players within `radius` of `at` who
  have less than ten seconds of it (`Warden.applyDarknessAround`).
  """
  def darken(state, at, radius) do
    for {uuid, %{session: %{player: player, life_stage: :alive}}} <- state.players,
        player.dimension == state.dimension,
        player.game_mode.current in [:survival, :adventure],
        distance(player, at) < radius * radius do
      uuid
    end
    |> Enum.reduce(state, fn uuid, acc ->
      Host.info(acc, uuid, {:splash, [@darkness], nil})
    end)
  end

  defp distance(%{x: px, y: py, z: pz}, {x, y, z}) do
    {dx, dy, dz} = {px - x, py - y, pz - z}
    dx * dx + dy * dy + dz * dz
  end

  defp save(state, key, now, ops) do
    resource = state.sections[key].resource
    saved = Sculk.save(resource, now)

    if saved === resource,
      do: state,
      else: ops.within.(state, key, fn _ -> Sculk.save(ops.enter.(state, key), now) end)
  end

  defp sound(state, position, name, category, volume, pitch) do
    at = Sculk.centre(position)
    publish(state, at, 16.0, heard_sound(name, category, at, volume, pitch))
  end

  defp heard_sound(name, category, at, volume, pitch),
    do: CombatPackets.sound(name, category, at, volume, pitch, :rand.uniform(1 <<< 62))

  defp publish(state, {x, _, z} = at, reach, packet) do
    key = Grid.section(state.dimension, Grid.chunk_key(floor(x), floor(z)))
    Valimc.World.publish(key, {:sound, at, reach, packet, nil})
  end
end
