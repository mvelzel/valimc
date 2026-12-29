defmodule Valimc.World.Section.Hearing do
  @moduledoc """
  The mobs of a section that listen (VMC-045c): a warden's `VibrationUser`,
  and an allay's (VMC-043l2), which hears note blocks, with its `JukeboxListener`.

  Before the section's mobs tick, each listening one tells where it is
  (`GameEvents.listen/3`), picks from what it heard since its last tick
  (`Vibrations`), and what has arrived goes into the native tick, whose brain
  makes of it what it does. A section without such a mob asks its store once
  whether it has one.

  What is on its way is the mob's own data, `listener`: nil, or `%{current:,
  arrives:, deaf:}` with the vibration, the game tick it arrives and the tick
  until which it hears nothing more. It is written only as one sets out or
  arrives, so it is saved and moves with the mob.

  An allay dances from the moment a jukebox within 10 blocks sounds: that is
  its data `dancing` and `jukebox`, written here and not by its brain.
  """
  alias Valimc.Data.{EntityTypes, Grid}
  alias Valimc.Entity.Store
  alias Valimc.Physics.BorderSnapshot
  alias Valimc.Player.Advancements
  alias Valimc.World.{Clock, GameEvents, Vibrations}
  alias Valimc.World.Scoreboard.Allies
  alias Valimc.World.Section
  alias Valimc.World.Section.{Mobs, Rules}

  @warden "minecraft:warden"
  @allay "minecraft:allay"
  @listeners [@warden, @allay]
  @radius 16
  # `JukeboxListener`'s, and how far off an allay's note block may be.
  @music 10
  @note_block 1024
  # `VIBRATION_COOLDOWN_TICKS`, a warden's.
  @deaf 40
  # The ticks without a word after which it listens no more.
  @silence 20
  @silent %{current: nil, arrives: 0, deaf: 0}

  @doc """
  The section with its mobs' listeners a tick on, and what reached them:
  `[{uuid, cell, source, owner}]` for the native tick, `source` and `owner`
  living ones as `{:player | :mob, uuid}` or nil.
  """
  def tick(%{entities: %{store: store}} = state) do
    if Enum.any?(@listeners, &Store.has_type?(store, &1)) do
      store
      |> Store.in_chunks(state.tickets.simulated, :mob)
      |> Enum.filter(fn {_, e} -> e.body.type in @listeners and e.body.alive end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({state, []}, &listen/2)
    else
      {state, []}
    end
  end

  defp listen({id, %{entity: e, body: body, native: ref}}, {state, received}) do
    now = state.game_tick
    {_, _, eye} = body.dimensions
    ear = {e.x, e.y + eye, e.z}
    me = {:listener, e.uuid}
    :ok = GameEvents.listen(me, ear, @radius, @silence)
    kept = body.data.listener || @silent
    # A tick saved in another run of the world counts from now.
    kept = %{kept | deaf: min(kept.deaf, now + @deaf)}

    heard = GameEvents.heard(me)

    listener =
      if heard == [],
        do: kept,
        else: set_out(kept, pick(state, e, body, ear, kept, heard), now)

    if listener.current != nil and listener.current != kept.current,
      do: show(state, e, eye, listener.current)

    {listener, arrived} = arrive(listener, now, body.type)

    state =
      if listener == kept,
        do: state,
        else:
          put_in(
            state.entities.store,
            Mobs.native_data(state.entities.store, ref, id, :listener, listener)
          )

    state = if body.type == @allay, do: music(state, id, ref, ear, body, heard), else: state
    received = if arrived, do: tell(state, e.uuid, body.type, arrived, received), else: received
    {state, received}
  end

  # `Allay.onReceiveVibration` takes a note block's alone.
  defp tell(_state, _uuid, @allay, %{event: event}, received) when event != :note_block_play,
    do: received

  defp tell(state, uuid, _type, arrived, received),
    do: [heard_by(state, uuid, arrived) | received]

  # `Allay.setJukeboxPlaying` for each jukebox it heard start or stop.
  defp music(state, id, ref, ear, body, heard) do
    listener = Vibrations.new(ear, @music, :allay)
    now = Map.take(body.data, [:dancing, :jukebox])

    next =
      for %{event: event, at: {x, y, z} = at} when event in [:jukebox_play, :jukebox_stop_play] <-
            heard,
          Vibrations.near?(listener, at),
          reduce: now do
        now -> played(event, {floor(x), floor(y), floor(z)}, now, not body.no_ai)
      end

    for {key, value} <- next, value != now[key], reduce: state do
      state ->
        store = Mobs.native_data(state.entities.store, ref, id, key, value)
        put_in(state.entities.store, store)
    end
  end

  defp played(:jukebox_play, cell, %{dancing: false} = now, thinks),
    do: %{now | jukebox: cell, dancing: thinks}

  defp played(:jukebox_stop_play, cell, %{jukebox: jukebox} = now, thinks)
       when jukebox in [nil, cell],
       do: %{now | jukebox: nil, dancing: now.dancing and not thinks}

  defp played(_event, _cell, now, _thinks), do: now

  # The best of what it heard (`VibrationSelector`), nil for none.
  defp pick(_state, _entity, _body, _ear, %{current: %{}}, _heard), do: nil

  defp pick(state, entity, body, ear, kept, heard) do
    start = Vibrations.new(ear, @radius, if(body.type == @allay, do: :allay, else: :warden))

    picked =
      Enum.reduce(heard, start, fn heard, listener ->
        case Vibrations.hears(listener, heard) do
          %{} = vibration ->
            if heard.tick >= kept.deaf and accepts?(state, entity, body, heard) and
                 not Vibrations.occluded?(heard.at, ear, &Rules.hopper_block(state, &1)),
               do: Vibrations.offer(listener, vibration, heard.tick),
               else: listener

          :avoided ->
            # A player's own sneaking alone counts (`canTriggerAvoidVibration`).
            %{source: %{uuid: uuid, player: player}} = heard
            if uuid == player, do: Advancements.trigger(player, :avoid_vibration)
            listener

          nil ->
            listener
        end
      end)

    with {vibration, _tick} <- picked.candidate, do: vibration
  end

  # `Allay.VibrationUser.canReceiveVibration`: while it likes a note block
  # it hears no other.
  defp accepts?(state, entity, %{type: @allay} = body, %{at: {x, y, z}}) do
    near = fn a, b -> abs(floor(a) - b) <= @note_block end

    not body.no_ai and
      case body.data.note_block do
        nil ->
          true

        {dimension, {nx, ny, nz} = cell} ->
          dimension == state.dimension and cell == {floor(x), floor(y), floor(z)} and
            near.(entity.x, nx) and near.(entity.y, ny) and near.(entity.z, nz)
      end
  end

  # `Warden.VibrationUser.canReceiveVibration`, but for its cooldown.
  defp accepts?(state, entity, body, %{at: {x, _, z}, source: source}) do
    not body.no_ai and body.data.pose not in [:digging, :emerging] and
      BorderSnapshot.contains?(Clock.border_snapshot(state.dimension), {floor(x), floor(z)}) ==
        {:ok, true} and
      (source == nil or not EntityTypes.living?(source.kind) or
         target?(state, entity, source))
  end

  # `canTargetEntity` of a living source: another warden, an armour stand and
  # one that is dead (whose death it does not hear) are none.
  defp target?(_state, _entity, %{kind: kind})
       when kind in [@warden, "minecraft:armor_stand"],
       do: false

  defp target?(state, entity, %{uuid: uuid, kind: "minecraft:player"}) do
    case Enum.find(state.player_sensed, &(&1.uuid == uuid)) do
      %{mode: mode} -> mode != :creative and not Allies.allied?(entity.uuid, uuid)
      nil -> false
    end
  end

  defp target?(state, entity, %{uuid: uuid}),
    do: alive?(state, uuid) and not Allies.allied?(entity.uuid, uuid)

  defp alive?(state, uuid) do
    Enum.any?(Section.group_stores(state), fn {_, store} ->
      with {:ok, {_, id, _}} <- Store.find(store, uuid),
           %{body: %{alive: alive}} <- store.entries[id],
           do: alive,
           else: (_ -> false)
    end)
  end

  # As `Vibrations.advance/2` counts it: it arrives after a tick a block, the
  # tick it sets out in being the first.
  defp set_out(listener, nil, _now), do: listener

  defp set_out(listener, vibration, now),
    do: %{
      listener
      | current: vibration,
        arrives: now + max(floor(vibration.distance) - 1, 0)
    }

  defp arrive(%{current: nil} = listener, _now, _type), do: {listener, nil}

  defp arrive(%{current: current, arrives: at} = listener, now, type) do
    if now >= at or at - now > @radius + 1,
      do: {%{listener | current: nil, arrives: 0, deaf: deaf(type, now)}, current},
      else: {listener, nil}
  end

  defp deaf(@warden, now), do: now + @deaf
  defp deaf(_type, _now), do: 0

  defp heard_by(state, uuid, %{at: {x, y, z}, source: source}) do
    cell = {floor(x), floor(y), floor(z)}
    responsible = (source && source[:by]) || source
    {uuid, cell, living(state, responsible), source && Map.get(source, :owner)}
  end

  defp living(_state, nil), do: nil
  defp living(_state, %{kind: "minecraft:player", uuid: uuid}), do: {:player, uuid}

  defp living(_state, %{kind: kind, uuid: uuid}),
    do: if(EntityTypes.living?(kind), do: {:mob, uuid})

  defp show(state, %{entity_id: id}, eye, %{at: {x, _, z} = at, distance: distance}) do
    packet = Vibrations.particle(at, {:entity, id, eye}, floor(distance))
    key = Grid.section(state.dimension, Grid.chunk_key(floor(x), floor(z)))
    Valimc.World.publish(key, {:sound, at, 32.0, packet})
  end
end
