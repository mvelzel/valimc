defmodule Valimc.World.Section.Riding do
  @moduledoc """
  The section's ridden vehicles that are not mobs (VMC-046a2; those that are
  are `Section.Mounts`'s, which takes the same requests). A vehicle's
  body holds who rides it, in order (`Valimc.Entity.Body`'s `passengers`:
  `{uuid, id, :player | :mob | :boat}`), and is the only record of it: a player's
  session keeps a copy, a mob's row names its vehicle.

  - **A player** gets on, drives, paddles and gets off by calls to the
    section holding the vehicle (`handle/3`). Every tick each player rider is
    told where its vehicle and seat are (`{:riders, _}`, the session's
    `Valimc.Player.Riding`); one no group hosts any more is let go.
  - **A mob** rides in Rust (`valimc_core::mobs::riding`): before the mobs
    tick, `sync/2` gives their section its vehicles and takes back who sits
    in them. Those a boat met get on then, and ride the same tick.
  - **A vehicle and its riders move as one.** The players' sessions live in
    the group that holds the vehicle's section; the mobs take their
    vehicle's steps across a border (`rider_steps/2`). A ridden vehicle
    waits at the border of another group's section until the groups merge.
  - **A cushion** (VMC-034r) is one with a single place that never moves. It
    sounds as somebody sits down and gets up; the mobs are given only those
    somebody sits on, and each once after any changed.
  - **A boat in a minecart** (VMC-046g, `Section.CarriedBoats`) is one of its
    passengers, with its own riders; it moves, travels and is saved with the
    minecart, and nobody drives it.
  - **A vehicle that goes** or throws its riders out tells them
    (`strand/3`): each finds its own place beside it or where it was.
  """
  import Valimc.World.Section
  alias Valimc.Data.{EntityTypes, Grid, Mth}
  alias Valimc.Entity.{Body, Cart, Cushion, NativeBody, Spatial, Store, Vehicle}
  alias Valimc.Native
  alias Valimc.Physics.Kernel
  alias Valimc.Player.Advancements
  alias Valimc.Player.State, as: PlayerState
  alias Valimc.Player.Storage
  alias Valimc.World.{Clock, View}
  alias Valimc.World.Section.{CarriedBoats, CommandCarts, Mounts, Plans, Shots, Vehicles}

  @cushion Cushion.type()

  # Ticks under water after which a boat takes nobody (`outOfControlTicks`).
  @sunk 60
  # The driver's moves kept until the boat's tick reads them.
  @max_moves 64

  @doc """
  A player's `action` on vehicle `uuid` of this section: `{reply, state}`.

  - `{:board, %{uuid, id, able}}`: `{:ok, ride}` (`ride/4`), `:full` when it
    takes nobody more (`canAddPassenger`), or `:refused`, also when the
    player isn't `able` to ride. With `force: true` (`/ride`) none of these.
  - `{:leave, player}`: `{:ok, %{position, size, passengers}}`.
  - `{:drive, player, %{position, yaw, pitch, on_ground, forward}}`: `{:ok, key, rests}`,
    the section the vehicle is in now, or `{:correct, position, yaw, pitch}`.
  - `{:paddle, player, {left, right}}`: `:ok`.
  - `{:fuel, stack, from}` (VMC-046b2): a player at `from` puts one of
    `stack` in a furnace minecart: `:ok` or `:refused`.
  - `{:command, command, track}` and `{:command_ran, command, result}`
    (VMC-046b3): a command block minecart's command and what it did
    (`Section.CommandCarts`): `:ok`.
  - `{:hold, player, {main, off}}` and `{:boost, player}` (VMC-046d1): the
    items a rider of a mob holds, and that it spurs the mob on: `:ok` or
    `:refused`.
  - `{:take, player, which}` (VMC-046a4): the vehicle leaves with the player,
    `{:ok, records}`, its record and those of the mobs on it; `:shared` when
    another player rides it (`:alone`) or rides before it (`:first`).
  - `{:mount, mob}` and `{:dismount, mob}` (`/ride`, VMC-053q3): the mob
    `mob`, or a boat on a minecart, gets on, whoever sits there already, or
    off: `:ok`, `:refused`, or `:apart` when it is not in this section.
  - `:get_off`: `uuid` is the rider itself, a mob that leaves what it rides
    (a spear's stab, VMC-060b1): `:ok` or `:refused`.
  - `{:return, records, rider}`: `records` come back, `rider` (`%{uuid, id}`
    or nil) on the vehicle: `{:ok, ride | nil}` or `{:refused, reason}`.

  `:gone` when the vehicle, or the rider on it, is not here, and `:busy`
  while a plan holds the store.
  """
  def handle(state, _uuid, {:return, records, rider}) do
    if write_busy(state) == nil, do: return(state, records, rider), else: {:busy, state}
  end

  def handle(state, uuid, {action, mob}) when action in [:mount, :dismount] do
    store = state.entities.store

    with {:busy, nil} <- {:busy, write_busy(state)},
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         {:ok, {_, rider, _}} <- Store.find(store, mob),
         %{body: body} <- store.entries[rider] || :apart do
      case {action, body} do
        {:mount, %NativeBody{}} -> mount(state, id, rider)
        {:dismount, %NativeBody{}} -> dismount(state, id, rider)
        {:mount, _} -> CarriedBoats.board(state, rider, id, true)
        {:dismount, _} -> {:ok, CarriedBoats.release(state, rider)}
      end
    else
      {:busy, _} -> {:busy, state}
      {:retry, _} -> {:busy, state}
      _ -> {:apart, state}
    end
  end

  def handle(state, uuid, :get_off) do
    store = state.entities.store

    with nil <- write_busy(state),
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{body: %NativeBody{shown: {_, _, _, _, _, vehicle}}} when vehicle != nil <-
           store.entries[id] do
      dismount(state, vehicle, id)
    else
      _ -> {:refused, state}
    end
  end

  def handle(state, uuid, action) do
    store = state.entities.store

    with nil <- write_busy(state),
         {:ok, {_, id, _}} <- Store.find(store, uuid) do
      case store.entries[id] do
        %{body: %Body{}} = entry -> act(state, id, entry, action)
        %{body: %NativeBody{}} = entry -> Mounts.act(state, id, entry, action)
        _ -> {:gone, state}
      end
    else
      {:retry, _} -> {:busy, state}
      _ -> {:gone, state}
    end
  end

  defp act(state, id, %{body: body} = entry, {:board, rider}) do
    riders = List.keydelete(body.passengers, rider.uuid, 0)
    forced = Map.get(rider, :force, false)

    cond do
      not Body.seats?(body) ->
        {:refused, state}

      not forced and
          (length(riders) >= Vehicle.seats(body.type) or match?(%{eye_water: true}, body.ride)) ->
        {:full, state}

      not forced and (not rider.able or Map.get(body.data, :sunk, 0) >= @sunk) ->
        {:refused, state}

      true ->
        seated = {rider.uuid, rider.id, :player}
        # A player sits before mobs (`Entity.addPassenger`).
        riders = if driver(riders) == nil, do: [seated | riders], else: riders ++ [seated]
        body = %{body | passengers: riders}
        state = put_body(state, id, body)
        boarded(state, id)
        state = if forced, do: state, else: creak(state, entry, :sit)
        {{:ok, ride(state, %{entry | body: body}, rider.uuid)}, state}
    end
  end

  defp act(state, id, %{entity: e, body: body}, {:leave, player}) do
    if List.keymember?(body.passengers, player, 0) do
      body = %{body | passengers: List.keydelete(body.passengers, player, 0)}
      left = %{position: at(e), size: size(body), way: Vehicle.way(body), passengers: ids(body)}
      {{:ok, left}, put_body(state, id, body)}
    else
      {:gone, state}
    end
  end

  defp act(state, id, %{body: body} = entry, {:drive, player, move}) do
    case {driver(body.passengers), body.ride} do
      # Nobody steers a minecart, or a boat in one.
      _ when not is_map_key(body.data, :paddles) -> {:gone, state}
      _ when is_tuple(body.mount) -> {:busy, state}
      {^player, %{first: first}} -> drive(state, id, entry, first, move)
      {_, nil} -> {:busy, state}
      _ -> {:gone, state}
    end
  end

  defp act(state, _id, %{body: %{mount: {_, cart}}}, {:take, _, _} = take)
       when cart != nil do
    case state.entities.store.entries[cart] do
      %{body: %Body{}} = entry -> act(state, cart, entry, take)
      _ -> {:busy, state}
    end
  end

  defp act(state, id, %{body: body}, {:take, player, which}) do
    # It gets off before the vehicle goes with it (`PlayerList.remove`).
    state =
      if which == :alone, do: creak(state, state.entities.store.entries[id], :get_up), else: state

    entries = state.entities.store.entries
    riders = CarriedBoats.aboard(entries, body)

    with true <- mine?(riders, player, which),
         mobs = for({_, mob, :mob} <- riders, on <- Mounts.stack(entries, mob), do: on),
         vehicles = [id | for({_, boat, :boat} <- riders, do: boat)],
         records = for(i <- vehicles ++ mobs, do: Store.record(entries[i])),
         true <- PlayerState.root_vehicle?(records) do
      # The mobs first: a vehicle that goes alone would put them down.
      store =
        Enum.reduce(mobs ++ vehicles, state.entities.store, fn i, store ->
          revision = store.entries[i].revision
          {:ok, store} = Store.remove(store, store.epoch, i, revision, i not in vehicles)
          store
        end)

      {{:ok, records}, put_entities(state, store)}
    else
      _ -> {:shared, state}
    end
  end

  defp act(state, id, %{body: body}, {:paddle, player, paddles}) do
    if driver(body.passengers) == player and Map.has_key?(body.data, :paddles) do
      body = put_in(body.data.paddles, paddles)
      {:ok, put_store(state, Store.change_body(state.entities.store, id, body))}
    else
      {:gone, state}
    end
  end

  # A furnace minecart (VMC-046b2).
  defp act(state, id, %{entity: e, body: body}, {:fuel, stack, from}) do
    case Cart.fuel(body, at(e), stack, from) do
      {:ok, data} -> {:ok, put_body(state, id, %{body | data: data})}
      :refused -> {:refused, state}
    end
  end

  defp act(state, id, %{body: %{data: %{command: _}}} = entry, action)
       when elem(action, 0) in [:command, :command_ran],
       do: {:ok, CommandCarts.put(state, id, entry, action)}

  defp act(state, _id, _entry, action) when elem(action, 0) in [:command, :command_ran],
    do: {:gone, state}

  # `Entity.startRiding` by command, whoever sits there already.
  defp mount(state, id, rider) do
    case state.entities.store.entries[id] do
      %{body: %NativeBody{}} ->
        mounted = climb(state, {rider, id}, true)
        if mounted == state, do: {:refused, state}, else: {:ok, reread(mounted, id)}

      %{body: %Body{} = body} ->
        state = if Body.seats?(body), do: sync(state, [{rider, id}], true), else: state

        case state.entities.store.entries[id].body do
          %{passengers: [_ | _] = seated} ->
            {if(List.keymember?(seated, rider, 1), do: :ok, else: :refused), state}

          _ ->
            {:refused, state}
        end

      _ ->
        {:refused, state}
    end
  end

  # `Entity.stopRiding`: put down beside a vehicle, on the place a mob gives.
  defp dismount(state, id, rider) do
    case state.entities.store.entries[id] do
      %{entity: e, body: %NativeBody{dimensions: {width, height, _}} = body} ->
        state = put_down(state, rider, at(e), {width, height}, Mounts.way(body))
        {:ok, reread(state, id)}

      %{entity: e, body: %Body{} = body} ->
        body = %{body | passengers: List.keydelete(body.passengers, rider, 1)}
        state = put_body(state, id, body)
        {:ok, put_down(state, rider, at(e), size(body), Vehicle.way(body))}

      _ ->
        {:refused, state}
    end
  end

  @doc """
  Mob `id` of section `key`, now on a lead, gets off what it rides
  (`Leashable.setLeashedTo`).
  """
  def led(%{key: key} = state, key, id) do
    case state.entities.store.entries[id] do
      %{body: %NativeBody{leash: %{restored: false}, shown: {_, _, _, _, _, vehicle}}}
      when vehicle != nil ->
        elem(dismount(state, vehicle, id), 1)

      _ ->
        state
    end
  end

  def led(state, key, id), do: sibling_effect(state, key, {:led, id})

  # What observers are shown of mob `id` after its passengers changed.
  defp reread(state, id) do
    store = state.entities.store

    case Native.mob_section_patch(store.native.ref, id, %{}) do
      {:ok, {_, events, {position, row}}} ->
        put_entities(state, Store.native_change(store, id, position, row, events))

      _ ->
        state
    end
  end

  defp mine?(passengers, player, :alone),
    do: match?([^player], for({uuid, _, :player} <- passengers, do: uuid))

  defp mine?(passengers, player, :first),
    do: match?([^player | _], for({uuid, _, :player} <- passengers, do: uuid))

  defp return(state, [vehicle | mobs], rider) do
    case Store.create_record(state.entities.store, state.key, vehicle) do
      {:ok, store, {_, id, _}} ->
        store = Enum.reduce(mobs, store, &seat_again(&2, state.key, &1))
        state = put_entities(state, store)

        # Who left the game in a boat in a minecart sits in the boat.
        seat = store.uuids[PlayerState.attached([vehicle | mobs])] || id
        state = if seat != id, do: CarriedBoats.settle(state, []), else: state
        back(state, seat, state.entities.store.entries[seat].body, rider)

      {:error, :item_handoff_busy} ->
        {:busy, state}

      {:error, reason} ->
        {{:refused, reason}, state}
    end
  end

  defp back(state, _id, %NativeBody{}, nil), do: {{:ok, nil}, state}

  defp back(state, id, %NativeBody{}, rider),
    do: Mounts.act(state, id, nil, {:board, Map.merge(rider, %{able: true, force: true})})

  defp back(state, id, body, rider) do
    riders = if rider, do: [{rider.uuid, rider.id, :player}], else: []
    body = %{body | passengers: riders}
    state = put_body(state, id, body)
    {{:ok, rider && ride(state, state.entities.store.entries[id], rider.uuid)}, state}
  end

  # A mob names its vehicle and sits in it as the mobs next tick (`sync/2`).
  defp seat_again(store, key, mob) do
    case Store.create_record(store, key, mob) do
      {:ok, store, _} -> store
      {:error, _} -> store
    end
  end

  @doc """
  The portal of vehicle `uuid` leads to `target` (VMC-046a4): `state` once its
  players were told, who take it along, or `:mobs` when none rides it.
  """
  def travel(state, uuid, target) do
    with {:ok, {_, id, _}} <- Store.find(state.entities.store, uuid),
         %{entity: e, body: body} <- state.entities.store.entries[id],
         vehicles = [{uuid, riders(body)} | boats(state, body)],
         [{_, [first | _]} | _] = vehicles <- Enum.reject(vehicles, &(elem(&1, 1) == [])) do
      effects =
        for {uuid, players} <- vehicles do
          travel = %{uuid: uuid, target: target, position: at(e), yaw: body.yaw, first: first}
          {:players, {:vehicle_travel, players, travel}}
        end

      %{state | sibling_effects: state.sibling_effects ++ effects}
    else
      _ -> :mobs
    end
  end

  defp riders(body) do
    seated = Map.get(body, :players) || Map.get(body, :passengers, [])
    for {rider, _, :player} <- seated, do: rider
  end

  # The boats a minecart carries, with the players in them.
  defp boats(state, %Body{passengers: seated}) do
    for {uuid, id, :boat} <- seated,
        %{body: boat} <- [state.entities.store.entries[id]],
        do: {uuid, riders(boat)}
  end

  defp boats(_state, _body), do: []

  # `handleMoveVehicle`.
  defp drive(state, id, %{entity: e, body: body} = entry, first, move) do
    from = at(e)
    {tx, ty, tz} = move.position
    target = {clamp(tx, 3.0e7), clamp(ty, 2.0e7), clamp(tz, 3.0e7)}
    yaw = Mth.wrap(move.yaw)
    pitch = Mth.wrap(move.pitch)
    {width, height} = size(body)

    driven = %{
      position: from,
      width: width,
      height: height,
      velocity: body.velocity,
      on_ground: body.on_ground,
      step: 0.0,
      stuck: Map.get(body.data, :stuck, {0.0, 0.0, 0.0}),
      first: first
    }

    solids = Vehicles.solids_around(state, id, entry, sub(target, from))

    case Kernel.drive(
           View.new(state.dimension),
           driven,
           target,
           solids,
           Clock.border_snapshot(state.dimension)
         ) do
      {:ok, {:moved, paths, rests}} ->
        moves = Enum.take(body.ride.moves ++ paths, -@max_moves)
        data = Map.replace(body.data, :stuck, {0.0, 0.0, 0.0})
        ride = %{body.ride | moves: moves}
        next = %{body | yaw: yaw, pitch: pitch, head_yaw: yaw, on_ground: move.on_ground}
        # What has no gravity hangs as if it stood.
        case go(state, id, entry, target, %{next | data: data, ride: ride}) do
          {{:ok, key}, state} -> {{:ok, key, rests or body.no_gravity}, state}
          corrected -> corrected
        end

      {:ok, :wrong} ->
        body = %{body | yaw: yaw, pitch: pitch, head_yaw: yaw}
        {{:correct, from, yaw, pitch}, put_body(state, id, body)}

      _ ->
        {{:correct, from, body.yaw, body.pitch}, state}
    end
  end

  defp go(state, id, entry, {x, _, z} = target, body) do
    route = Grid.section(state.dimension, Grid.chunk_key(x, z))
    {_, sx, sz} = route

    if {sx, sz} == state.key or local_destination?(state, route) do
      step = %{id: id, revision: entry.revision, position: target, body: body}
      state = Plans.route_bodies(state, [step])
      # Observers read what changed with the tick, or at once who owns it.
      state = if {sx, sz} == state.key, do: state, else: publish_item_views(state)
      {{:ok, {sx, sz}}, state}
    else
      {{:correct, at(entry.entity), entry.body.yaw, entry.body.pitch}, state}
    end
  end

  @doc """
  Before the section's mobs tick: its vehicles and their riders, `boarding`
  (`[{mob, vehicle}]`) among them, are given to its mobs' section and read
  back; every player rider is told where it sits. With `force` those
  boarding get on as `/ride` puts them.
  """
  def sync(state, boarding \\ [], force \\ false) do
    store = state.entities.store
    vehicles = Spatial.vehicles(store.spatial) ++ cushions(state, boarding)

    if (vehicles == [] and not state.mounted) or write_busy(state) != nil do
      state
    else
      state = Enum.reduce(vehicles, state, &hosted(&2, &1))
      riders = seat(state, vehicles)

      {state, riders} =
        case Enum.reduce(boarding, state, &climb(&2, &1, force)) do
          ^state -> {state, riders}
          boarded -> {boarded, seat(boarded, vehicles)}
        end

      state = Enum.reduce(vehicles, state, &passengers(&2, &1, riders))

      for {mob, vehicle} <- boarding,
          %{body: %Body{passengers: seated}} <- [state.entities.store.entries[vehicle]],
          List.keymember?(seated, mob, 1),
          do: boarded(state, vehicle)

      seen = state.entities.store.spatial.cushions
      told(%{state | mounted: vehicles != [], cushions_seen: seen}, vehicles)
    end
  end

  # Those somebody sits on or gets on, and all of them once after a change: a
  # mob saved on one names it.
  defp cushions(%{entities: %{store: %{spatial: %{cushions: none}}}}, _boarding)
       when none == %{},
       do: []

  defp cushions(state, boarding) do
    spatial = state.entities.store.spatial
    all = spatial.cushions !== state.cushions_seen
    on = for {_, id} <- boarding, is_map_key(spatial.cushions, id), do: id
    Enum.uniq(Spatial.cushions(spatial, all) ++ on)
  end

  @doc "`START_RIDING_TRIGGER`: every player on a vehicle that somebody got on."
  def boarded(state, id) do
    entries = state.entities.store.entries
    %{entity: e, body: body} = entries[id]

    passengers =
      for {_, rider, kind} <- body.passengers do
        case {kind, entries[rider]} do
          {:player, _} -> %{type: "minecraft:player"}
          {_, %{body: %{type: type}}} -> %{type: type}
          _ -> %{type: "minecraft:player"}
        end
      end

    vehicle = %{type: body.type, position: at(e), passengers: passengers}

    for {player, _, :player} <- body.passengers,
        do: Advancements.trigger(player, :started_riding, %{vehicle: vehicle})
  end

  # A player whose session ended without a word (its group stopped) is let go.
  defp hosted(state, id) do
    body = state.entities.store.entries[id].body

    case Enum.reject(body.passengers, fn {uuid, _, kind} ->
           kind == :player and not Storage.hosted?(uuid)
         end) do
      riders when riders == body.passengers -> state
      riders -> put_body(state, id, %{body | passengers: riders})
    end
  end

  # Who sits in each vehicle: `%{id => [{uuid, id, seat}]}`.
  defp seat(%{entities: %{store: %{native: nil}}}, _vehicles), do: nil

  defp seat(state, vehicles) do
    store = state.entities.store

    mounts =
      for id <- vehicles, %{entity: e, body: body} = entry = store.entries[id] do
        %{
          id: id,
          uuid: e.uuid,
          type: body.type,
          position: at(e),
          yaw: body.yaw,
          spin: Map.get(body.data, :spin, 0.0),
          sunken: Map.get(body.data, :status) in [:under_water, :under_flowing_water],
          ticks: Store.simulated?(entry, state.game_tick),
          velocity: body.velocity,
          tick: state.game_tick || 0,
          passengers: for({uuid, rider, kind} <- body.passengers, do: {uuid, rider, kind != :mob})
        }
      end

    {:ok, riders} = Native.mob_section_mounts(store.native.ref, mounts)
    Map.new(riders)
  end

  defp climb(state, {mob, vehicle}, force) do
    store = state.entities.store

    case store.native && Native.mob_section_board(store.native.ref, mob, vehicle, force) do
      {:ok, {id, position, row}} ->
        put_entities(state, Store.native_change(store, id, position, row, []))

      _ ->
        state
    end
  end

  defp passengers(state, _id, nil), do: state

  defp passengers(state, id, riders) do
    body = state.entities.store.entries[id].body

    seated =
      for {uuid, rider, _seat} <- Map.get(riders, id, []) do
        case List.keyfind(body.passengers, uuid, 0) do
          nil -> {uuid, rider, :mob}
          {_, _, kind} -> {uuid, rider, kind}
        end
      end

    if seated == body.passengers,
      do: state,
      else: put_body(state, id, %{body | passengers: seated})
  end

  defp told(state, vehicles) do
    store = state.entities.store

    riders =
      for id <- vehicles,
          %{body: body} = entry = store.entries[id],
          {uuid, _, :player} <- body.passengers,
          do: {uuid, ride(state, entry, uuid)}

    if riders == [],
      do: state,
      else: %{state | sibling_effects: state.sibling_effects ++ [{:players, {:riders, riders}}]}
  end

  @doc """
  What a session keeps of the vehicle its player rides: `%{uuid, id, type,
  key, position, yaw, passengers, carried, seat}`, `passengers` their network
  ids, `carried` whether it is a boat in a minecart and `seat` where the
  player sits.
  """
  def ride(state, %{entity: e, body: body}, player) do
    index = Enum.find_index(body.passengers, &(elem(&1, 0) == player))
    seat = {index, length(body.passengers)}
    position = at(e)

    %{
      uuid: e.uuid,
      id: e.entity_id,
      type: body.type,
      key: state.key,
      position: position,
      yaw: body.yaw,
      passengers: ids(body),
      carried: Body.carried?(body),
      seat: Native.vehicle_seat(body.type, "minecraft:player", position, body.yaw, seat)
    }
  end

  @doc """
  The steps mobs riding the vehicles of `steps` (each with its `body`) take
  with them, at their vehicle's position; a mob on a mob too.
  """
  def rider_steps(state, steps) do
    entries = state.entities.store.entries

    for %{id: id, position: position} = step <- steps,
        rider <- riders(step, entries[id]),
        mob <- moved_with(entries, rider),
        do: %{id: mob, revision: entries[mob].revision, position: position}
  end

  defp moved_with(entries, {_, id, :mob}), do: Mounts.stack(entries, id)
  defp moved_with(_entries, {_, _, :player}), do: []

  defp moved_with(entries, {_, id, :boat}) do
    case entries[id] do
      %{body: %Body{passengers: seated}} ->
        [id | for({_, _, :mob} = rider <- seated, i <- moved_with(entries, rider), do: i)]

      _ ->
        []
    end
  end

  defp riders(%{body: %Body{passengers: riders}}, _entry), do: riders
  defp riders(_step, %{body: %Body{passengers: riders}}), do: riders
  defp riders(_step, _entry), do: []

  @doc "Whether `step`'s entity is a vehicle with riders, or a mob with players."
  def ridden?(state, %{id: id} = step) do
    entry = state.entities.store.entries[id]
    match?(%{body: %{players: [_ | _]}}, entry) or riders(step, entry) != []
  end

  @doc """
  The riders of a vehicle of `size` (`{width, height}`) at `position` lose
  it: `gone` when it is no longer there, else it threw them out, its `way`
  (`Vehicle.way/1`). The last gets off first (`ejectPassengers`).
  """
  def strand(state, passengers, %{gone: gone, position: position, size: size} = left) do
    way = if gone, do: :gone, else: left.way

    state =
      for {_, id, kind} <- Enum.reverse(passengers), kind != :player, reduce: state do
        acc ->
          if kind == :mob,
            do: put_down(acc, id, position, size, way),
            else: CarriedBoats.release(acc, id)
      end

    case for {uuid, _, :player} <- Enum.reverse(passengers), do: uuid do
      [] ->
        state

      players ->
        %{
          state
          | sibling_effects: state.sibling_effects ++ [{:players, {:stranded, players, left}}]
        }
    end
  end

  defp put_down(state, id, position, size, way) do
    store = state.entities.store

    with %{entity: e, body: %NativeBody{dimensions: {width, height, _}} = row} <-
           store.entries[id],
         way = with({:beside, yaw} <- way, do: {:beside, yaw, right_handed?(store, id)}),
         rider = %{position: at(e), width: width, heights: [height], yaw: row.yaw},
         {:ok, {to, _}} <-
           Kernel.get_off(
             View.new(state.dimension),
             position,
             size,
             rider,
             way,
             Clock.border_snapshot(state.dimension)
           ) do
      alight(state, id, to)
    else
      _ -> state
    end
  end

  defp right_handed?(store, id) do
    [record] = Native.mob_section_records(store.native.ref, [id])
    not Map.get(record.mob, :left_handed, false)
  end

  defp alight(state, id, to) do
    store = state.entities.store

    case Native.mob_section_alight(store.native.ref, id, to) do
      {:ok, {id, position, row}} ->
        put_entities(state, Store.native_change(store, id, position, row, []))

      _ ->
        state
    end
  end

  @doc """
  The `passengers` of a vehicle that landed on block `state` after falling
  `distance` take its fall too (`propagateFallToPassengers`).
  """
  def landed(state, [], _fall), do: state

  def landed(state, passengers, {block, distance} = fall) do
    state =
      for {_, id, :boat} <- passengers,
          %{body: %Body{passengers: seated}} <- [state.entities.store.entries[id]],
          reduce: state,
          do: (acc -> landed(acc, seated, fall))

    state =
      for {_, id, :mob} <- passengers, reduce: state do
        acc ->
          store = acc.entities.store

          case Native.mob_section_land(store.native.ref, id, block, distance) do
            {:ok, {_, events, {position, row}}} ->
              put_entities(acc, Store.native_change(store, id, position, row, events))

            _ ->
              acc
          end
      end

    case for {uuid, _, :player} <- passengers, do: uuid do
      [] ->
        state

      players ->
        effect = {:players, {:vehicle_landed, players, fall}}
        %{state | sibling_effects: state.sibling_effects ++ [effect]}
    end
  end

  @doc "The player driving a vehicle with `passengers`: the first, if it is one."
  def driver([{uuid, _, :player} | _]), do: uuid
  def driver(_passengers), do: nil

  # Who gets up from a cushion is heard (`Cushion.removePassenger`).
  defp put_body(state, id, %Body{type: @cushion, passengers: left} = body) do
    entry = state.entities.store.entries[id]
    state = put_entities(state, Store.change_body(state.entities.store, id, body))
    up = for {uuid, _, _} <- entry.body.passengers, not List.keymember?(left, uuid, 0), do: uuid
    Enum.reduce(up, state, fn _, state -> creak(state, entry, :get_up) end)
  end

  defp put_body(state, id, body),
    do: put_entities(state, Store.change_body(state.entities.store, id, body))

  defp creak(state, %{body: %Body{type: @cushion}, entity: e} = entry, what),
    do: Shots.projectile_effect(state, entry, Cushion.sound(what, at(e)))

  defp creak(state, _entry, _what), do: state

  defp put_store(state, store), do: %{state | entities: %{state.entities | store: store}}

  defp ids(body), do: Enum.map(body.passengers, &elem(&1, 1))
  defp at(e), do: {e.x * 1.0, e.y * 1.0, e.z * 1.0}
  defp sub({ax, ay, az}, {bx, by, bz}), do: {ax - bx, ay - by, az - bz}
  defp clamp(v, limit), do: v |> max(-limit) |> min(limit)

  defp size(%{type: type}) do
    %{width: width, height: height} = EntityTypes.fetch(type)
    {width * 1.0, height * 1.0}
  end
end
