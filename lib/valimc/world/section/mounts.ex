defmodule Valimc.World.Section.Mounts do
  @moduledoc """
  The section's mobs that players ride (VMC-046c2), beside its other
  vehicles (`Section.Riding`, whose requests it answers for a mob). The mob
  itself, in Rust, holds who rides it (`valimc_core::mobs::riding`); its row
  names the players (`NativeBody`'s `players`).

  - **Its driver** is the first of them on a mob that lets itself be driven
    (`Kind::drivable`: a saddled horse, or a saddled pig whose rider holds a
    carrot on a stick, as its session says): a move its client sends is
    checked and made at once, and what it did to the mob (steps, a fall, the
    blocks passed) is the mob's next tick's.
  - **After the mobs' tick** (`tick/1`) every player on one is told where it
    sits. A section without ridden mobs pays one look at an empty map.
  - **A rider's client** gets the mob's effects with its seat, as it reckons
    how the mob moves.
  - **What a mob does to its riders** comes as effects of its tick: a fall
    they share (`{:fell_with, block, distance}`), or that it throws them off
    (`{:thrown, players}`).
  """
  import Valimc.World.Section
  alias Valimc.Data.{EntityTypes, Grid, Mth}
  alias Valimc.Entity.{Body, NativeBody, Spatial, Store}
  alias Valimc.Native
  alias Valimc.Physics.Kernel
  alias Valimc.Player.Advancements
  alias Valimc.Player.State, as: PlayerState
  alias Valimc.Player.Storage
  alias Valimc.World.{Clock, GameEvents, View}
  alias Valimc.World.Section.Plans

  # Whose jump is a dash, which a listener notices (`handleStartJump`).
  @dashers ~w(minecraft:camel minecraft:camel_husk minecraft:nautilus minecraft:zombie_nautilus)

  @doc "`Section.Riding.handle/3` for the mob `entry`."
  def act(state, id, _entry, {:board, rider}) do
    force = Map.get(rider, :force, false)

    with true <- force or rider.able,
         {:ok, state} <-
           change(state, id, &Native.mob_section_seat(&1, id, {rider.uuid, rider.id}, force)) do
      boarded(state, id)
      {{:ok, ride(state, id, rider.uuid)}, state}
    else
      _ -> {:refused, state}
    end
  end

  def act(state, id, %{entity: e, body: body}, {:leave, player}) do
    case change(state, id, &Native.mob_section_unseat(&1, id, player)) do
      {:ok, state} ->
        {ids, _} = Body.riding(state.entities.store.entries[id].body)
        left = %{position: at(e), size: size(body), way: way(body), passengers: ids}
        {{:ok, left}, state}

      :error ->
        {:gone, state}
    end
  end

  def act(state, id, entry, {:drive, player, move}), do: drive(state, id, entry, player, move)

  def act(state, id, %{body: %{type: type}} = entry, {:jump, player}) do
    store = state.entities.store

    case Native.mob_section_jump(store.native.ref, id, player) do
      {:ok, {events, {id, position, row}}} ->
        if type in @dashers,
          do: GameEvents.emit(:entity_action, position, fn -> GameEvents.source(entry) end)

        {:ok, put_entities(state, Store.native_change(store, id, position, row, events))}

      _ ->
        {:gone, state}
    end
  end

  # What a rider holds now (`Riding::driver_holds`), and its stick used
  # (`ItemSteerable.boost`, VMC-046d1).
  def act(state, id, _entry, {:hold, player, items}),
    do: done(state, change(state, id, &Native.mob_section_hold(&1, id, player, items)))

  def act(state, id, _entry, {:boost, player}),
    do: done(state, change(state, id, &Native.mob_section_boost(&1, id, player)))

  # A mob that rides something itself stays there when its player goes.
  def act(state, id, %{body: %{players: players} = body}, {:take, player, which}) do
    entries = state.entities.store.entries

    with true <- mine?(players, player, which),
         {ids, nil} <- Body.riding(body),
         mobs = for(rider <- ids, is_map_key(entries, rider), on <- stack(entries, rider), do: on),
         records = for(i <- [id | mobs], do: Store.record(entries[i])),
         true <- PlayerState.root_vehicle?(records),
         # Its player is off it, so that it goes without a word.
         {:ok, state} <- change(state, id, &Native.mob_section_unseat(&1, id, player)) do
      store =
        Enum.reduce(mobs ++ [id], state.entities.store, fn i, store ->
          {:ok, store} = Store.remove(store, store.epoch, i, store.entries[i].revision)
          store
        end)

      {{:ok, records}, put_entities(state, store)}
    else
      _ -> {:shared, state}
    end
  end

  def act(state, _id, _entry, _action), do: {:gone, state}

  defp done(_state, {:ok, state}), do: {:ok, state}
  defp done(state, :error), do: {:refused, state}

  defp mine?([{player, _, _}], player, :alone), do: true
  defp mine?([{player, _, _} | _], player, :first), do: true
  defp mine?(_players, _player, _which), do: false

  @doc "Mob `id` and every mob on it, however high."
  def stack(entries, id) do
    case entries[id] do
      %{body: %NativeBody{} = body} ->
        {on_top, _} = Body.riding(body)
        [id | Enum.flat_map(on_top, &stack(entries, &1))]

      _ ->
        []
    end
  end

  # `handleMoveVehicle`.
  defp drive(state, id, %{entity: e, body: body} = entry, player, move) do
    from = at(e)
    {tx, ty, tz} = move.position
    target = {clamp(tx, 3.0e7), clamp(ty, 2.0e7), clamp(tz, 3.0e7)}
    move = %{move | position: target, yaw: Mth.wrap(move.yaw), pitch: Mth.wrap(move.pitch)}
    route = Grid.section(state.dimension, Grid.chunk_key(tx, tz))
    {_, sx, sz} = route
    here = {sx, sz} == state.key

    solids =
      for {_, store} <- near_fleet(state),
          {solid, box} <- store.spatial.solids,
          solid != id,
          do: box

    solids = herd(state, id, body) ++ solids

    with true <- here or local_destination?(state, route),
         {:ok, verdict, {^id, position, row}} <-
           Kernel.drive_mob(
             View.new(state.dimension),
             state.entities.store.native.ref,
             {id, player, from, body},
             move,
             solids,
             Clock.border_snapshot(state.dimension)
           ) do
      cond do
        verdict == :moved and here ->
          store = Store.native_change(state.entities.store, id, position, row, [])
          {{:ok, state.key, rests?(row)}, put_store(state, store)}

        verdict == :moved ->
          crossed = cross(state, id, entry, position, NativeBody.merge(row, body))
          {{:ok, {sx, sz}, rests?(row)}, crossed}

        true ->
          store = Store.native_change(state.entities.store, id, position, row, [])
          {{:correct, position, row.yaw, row.pitch}, put_store(state, store)}
      end
    else
      {:error, :missing} -> {:gone, state}
      _ -> {{:correct, from, body.yaw, body.pitch}, state}
    end
  end

  # Whether it stands on something; what has no gravity hangs as if it did.
  defp rests?(row), do: row.on_ground or row.no_gravity

  # The boxes that bar a happy ghast besides: others that carry someone
  # (`HappyGhast.canBeCollidedWith`, VMC-097c).
  defp herd(state, id, %{type: "minecraft:happy_ghast" = type}) do
    for {_, store} <- near_stores(state),
        other <- Spatial.ridden(store.spatial),
        other != id,
        %{entity: e, body: %{type: ^type, alive: true} = body} <- [store.entries[other]],
        do: Body.box(body, at(e))
  end

  defp herd(_state, _id, _body), do: []

  # Over the border of a section of this group, with the mobs on it.
  defp cross(state, id, %{revision: revision}, position, row) do
    entries = state.entities.store.entries
    [_ | mobs] = stack(entries, id)
    step = %{id: id, revision: revision, position: position, body: row}
    riders = for mob <- mobs, do: %{id: mob, revision: entries[mob].revision, position: position}
    state |> Plans.route_bodies([step | riders]) |> publish_item_views()
  end

  @doc "After the section's mobs ticked: who rides one hears where it sits."
  def tick(state) do
    store = state.entities.store

    case Spatial.ridden(store.spatial) do
      [] ->
        state

      ids ->
        if write_busy(state) == nil do
          state = Enum.reduce(ids, state, &hosted(&2, &1))
          told(state, Spatial.ridden(state.entities.store.spatial))
        else
          state
        end
    end
  end

  # A player whose session ended without a word (its group stopped) is let go.
  defp hosted(state, id) do
    for {player, _, _} <- state.entities.store.entries[id].body.players,
        not Storage.hosted?(player),
        reduce: state do
      state ->
        case change(state, id, &Native.mob_section_unseat(&1, id, player)) do
          {:ok, state} -> state
          :error -> state
        end
    end
  end

  defp told(state, ids) do
    case for({_, player, ride} <- rides(state, ids), do: {player, ride}) do
      [] -> state
      riders -> tell(state, {:riders, riders})
    end
  end

  # What sessions keep of the mobs `ids` (`Section.Riding.ride/3`), with the
  # effects their riders see on them.
  defp rides(state, ids) do
    store = state.entities.store
    {:ok, mobs} = Native.mob_section_seats(store.native.ref, ids)

    for {id, position, yaw, lava, effects, seats} <- mobs,
        %{entity: e, body: body} = store.entries[id],
        {passengers, _} = Body.riding(body),
        {player, seat} <- seats do
      ride = %{
        uuid: e.uuid,
        id: id,
        type: body.type,
        key: state.key,
        position: position,
        yaw: yaw,
        passengers: passengers,
        lava: lava,
        effects: effects,
        driven: Body.driven?(body),
        seat: seat
      }

      {id, player, ride}
    end
  end

  @doc "What the session of `player` keeps of the mob `id` it rides."
  def ride(state, id, player) do
    Enum.find_value(rides(state, [id]), fn {_, rider, ride} -> rider == player && ride end)
  end

  @doc "What mobs did to the players on them in the tick that made `steps`."
  def effects(state, steps, entries) do
    for step <- steps, effect <- step.effects, reduce: state do
      state -> effect(state, step, effect, entries)
    end
  end

  defp effect(state, %{body: %{players: [_ | _] = players}}, {:fell_with, block, distance}, _),
    do: tell(state, {:vehicle_landed, Enum.map(players, &elem(&1, 0)), {block, distance}})

  defp effect(state, %{id: id, body: body} = step, {:thrown, players}, entries) do
    left = %{
      gone: false,
      vehicle: entries[id].entity.uuid,
      position: step.position,
      size: size(body),
      way: way(body)
    }

    tell(state, {:stranded, Enum.reverse(Enum.map(players, &elem(&1, 0))), left})
  end

  defp effect(state, _step, _effect, _entries), do: state

  defp tell(state, message),
    do: %{state | sibling_effects: state.sibling_effects ++ [{:players, message}]}

  # `START_RIDING_TRIGGER`.
  defp boarded(state, id) do
    entries = state.entities.store.entries
    %{entity: e, body: body} = entries[id]
    {ids, _} = Body.riding(body)

    passengers =
      for rider <- ids do
        case entries[rider] do
          %{body: %{type: type}} -> %{type: type}
          _ -> %{type: "minecraft:player"}
        end
      end

    vehicle = %{type: body.type, position: at(e), passengers: passengers}

    for {player, _, _} <- body.players,
        do: Advancements.trigger(player, :started_riding, %{vehicle: vehicle})
  end

  # What `call` changes of mob `id` in its section.
  defp change(%{entities: %{store: %{native: %{ref: ref}} = store}} = state, _id, call) do
    case call.(ref) do
      {:ok, {id, position, row}} ->
        {:ok, put_entities(state, Store.native_change(store, id, position, row, []))}

      _ ->
        :error
    end
  end

  # Where its riders get off (`getDismountLocationForPassenger`).
  def way(%{type: type, yaw: yaw}) do
    case EntityTypes.fetch(type).dismount do
      way when way in [:beside, :around] -> {way, yaw * 1.0}
      way -> way
    end
  end

  defp put_store(state, store), do: %{state | entities: %{state.entities | store: store}}
  defp at(e), do: {e.x * 1.0, e.y * 1.0, e.z * 1.0}
  defp clamp(v, limit), do: v |> max(-limit) |> min(limit)
  defp size(%{dimensions: {width, height, _}}), do: {width, height}
end
