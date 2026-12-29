defmodule Valimc.World.Section.Vehicles do
  @moduledoc """
  The section's boats and minecarts (VMC-046a1, VMC-046b2): each tick the
  boats step (`Section.Boats`), then the minecarts (`Section.Carts`), then
  those who got in and out are told (`Section.Riding`). A section without
  vehicles pays one map size check for them.

  Both kinds share what is here: which of them tick, the entities around
  them, and the effects a tick of the physics kernel leaves.
  """
  import Valimc.World.Section
  alias Valimc.Data.{Box, EntityTypes, Grid}
  alias Valimc.Entity.{Boat, Body, NativeBody, Spatial, Store}
  alias Valimc.Native
  alias Valimc.Physics.{CollisionContext, Kernel}
  alias Valimc.World.{Clock, Dimension, Explosion, View}
  alias Valimc.World.Section.{Boats, CarriedBoats, Carts, Items, Plans, Riding, Rules, Shots}

  # Living types no vehicle meets (`isPushable` false).
  @unpushable ["minecraft:bat"]
  @stand "minecraft:armor_stand"
  # How far past a vehicle's box and motion the entities it may meet are read.
  @halo 5.0

  @doc "One tick of the section's simulated vehicles, then who rides them."
  def tick(state) do
    if map_size(state.entities.store.spatial.vehicles) == 0 or write_busy(state) != nil do
      Riding.sync(state)
    else
      state |> fallen_out() |> ticking() |> move()
    end
  end

  # Those that rest carry nobody. Once the mobs' section has been given them so
  # twice (`riding::Trail` keeps two ticks) it knows all there is to know until
  # a vehicle or a mob comes or goes.
  defp move({state, [], []}) do
    %{vehicles: vehicles, cushions: cushions} = spatial = state.entities.store.spatial

    if map_size(state.resting_carts) == map_size(vehicles) and cushions == %{} do
      mobs = Spatial.of_kind(spatial, :mob)

      case state.mounts_known do
        {2, was, there} when was === vehicles and there === mobs ->
          state

        {1, was, there} when was === vehicles and there === mobs ->
          %{Riding.sync(state) | mounts_known: {2, vehicles, mobs}}

        _ ->
          %{Riding.sync(state) | mounts_known: {1, vehicles, mobs}}
      end
    else
      board(state, [], [])
    end
  end

  defp move({state, boats, carts}) do
    {state, in_boats} = Boats.tick(state, boats)
    {state, in_carts} = Carts.tick(state, carts)
    board(state, in_boats, in_carts)
  end

  defp board(state, in_boats, in_carts) do
    {mobs, taken} =
      Enum.split_with(in_carts, fn {id, _} -> mob?(state.entities.store.entries[id].body) end)

    %{state | mounts_known: nil}
    |> CarriedBoats.settle(taken)
    |> Riding.sync(in_boats ++ mobs)
  end

  # `Entity.checkBelowWorld`: gone, with what it carried.
  defp fallen_out(state) do
    bottom = elem(Dimension.bounds(state.dimension), 0) - 64
    store = state.entities.store

    for id <- Spatial.vehicles(store.spatial),
        store.entries[id].entity.y < bottom,
        reduce: state,
        do: (acc -> change_group_entry(acc, acc.key, acc.entities.store, id, :remove))
  end

  # Those that tick now; the others rest on.
  defp ticking(state) do
    store = state.entities.store

    simulated =
      for id <- Spatial.vehicles(store.spatial),
          %{entity: e} = entry <- [store.entries[id]],
          MapSet.member?(state.tickets.simulated, Grid.chunk_key(e.x, e.z)),
          not Store.simulated?(entry, state.game_tick) do
        {id, entry}
      end

    resting = resting(state, simulated)
    moving = Enum.reject(simulated, fn {id, _} -> is_map_key(resting, id) end)

    {boats, carts} =
      Enum.split_with(moving, fn {_, %{body: %{type: type}}} -> Boat.boat?(type) end)

    {%{state | resting_carts: resting}, boats, carts}
  end

  # How far around a resting vehicle anything that moves ends its rest: past
  # what `around/3` and the kernel read.
  @alone 7.0

  @doc """
  The vehicles `ids`, whose tick changed nothing and did nothing, may rest
  (VMC-100): while nobody is near one, each tick would be the same again
  until its body, a block around it or the border changes.
  """
  def rest(state, ids) do
    border = border(state)

    resting =
      for id <- ids,
          %{entity: e, body: body} <- [state.entities.store.entries[id]],
          chunks = chunks_around(e),
          read = Enum.map(chunks, &published(state, &1)),
          Enum.all?(read),
          into: %{},
          do: {id, {body, {e.x, e.y, e.z}, chunks, read, border, state.game_tick}}

    %{state | resting_carts: Map.merge(state.resting_carts, resting)}
  end

  @doc """
  Whether vehicle `id` has rested since before this tick: it touches what it did
  then, and a block that changed under it would have woken it.
  """
  def settled?(state, id) do
    case state.resting_carts do
      %{^id => {_, _, _, _, _, since}} -> since < state.game_tick
      _ -> false
    end
  end

  @doc "Whether any vehicle of the section is not `settled?/2`."
  def unsettled?(%{entities: %{store: %{spatial: %{vehicles: vehicles}}}} = state),
    do: Enum.any?(vehicles, fn {id, _} -> not settled?(state, id) end)

  defp rests?(state, id, %{entity: e, body: body}, apart, border) do
    case state.resting_carts do
      %{^id => {^body, at, chunks, read, ^border, _since}} ->
        at == {e.x, e.y, e.z} and apart[id] == at and
          Enum.map(chunks, &published(state, &1)) == read and alone?(state, id, at, chunks)

      _ ->
        false
    end
  end

  defp chunks_around(%{x: x, z: z}),
    do:
      Enum.uniq(
        for dx <- [-@alone, @alone], dz <- [-@alone, @alone], do: Grid.chunk_key(x + dx, z + dz)
      )

  # The blocks of a chunk of the group as they were last published.
  defp published(state, chunk) do
    with %{publication: _} = section <- holder(state, chunk),
         :absent <- Items.chunk_publication(section, chunk),
         do: nil
  end

  # What of the group holds a chunk: this section, or what it knows of another.
  defp holder(state, chunk) do
    case Grid.region_key(chunk) do
      key when key == state.key -> state
      key -> state.siblings[key]
    end
  end

  defp held(%{entities: %Store{} = store}), do: store
  defp held(%{entities: %{store: store}}), do: store

  # What is kept of those of `vehicles` that rest on.
  defp resting(%{resting_carts: none}, _vehicles) when none == %{}, do: none

  defp resting(state, vehicles) do
    apart = Rules.once(:vehicles_apart, fn -> apart(state) end)
    border = border(state)

    case for {id, entry} <- vehicles, not rests?(state, id, entry, apart, border), do: id do
      [] when map_size(state.resting_carts) == length(vehicles) ->
        state.resting_carts

      _ when vehicles == [] ->
        %{}

      woken ->
        state.resting_carts |> Map.take(Enum.map(vehicles, &elem(&1, 0))) |> Map.drop(woken)
    end
  end

  # The vehicles of the group no mob is near, each with its place.
  defp apart(state) do
    group = for {key, %{entities: store}} <- state.siblings, key != state.key, do: store
    stores = [state.entities.store | group]
    refs = for %{native: %{ref: ref}} <- stores, do: ref

    vehicles =
      for %{spatial: %{vehicles: vehicles}, entries: entries} <- stores,
          {id, _} <- vehicles,
          %{entity: e} <- [entries[id]],
          do: {id, {e.x, e.y, e.z}}

    beside = Native.mob_sections_beside(refs, Enum.map(vehicles, &elem(&1, 1)), @alone)
    for {{id, at}, false} <- Enum.zip(vehicles, beside), into: %{}, do: {id, at}
  end

  # Whether neither a player nor anything else but a mob is near.
  defp alone?(state, id, {x, y, z}, chunks) do
    near? = fn {ox, oy, oz} ->
      abs(ox - x) < @alone and abs(oy - y) < @alone and abs(oz - z) < @alone
    end

    sections = chunks |> Enum.map(&Grid.region_key/1) |> Enum.uniq()

    not Enum.any?(sections, fn key ->
      Enum.any?(Rules.standing(state, key), &near?.(&1.position))
    end) and
      not Enum.any?(chunks, fn chunk ->
        store = held(holder(state, chunk))

        Enum.any?(Spatial.ids(store.spatial, chunk, :object), fn other ->
          %{entity: e} = store.entries[other]
          other != id and near?.({e.x, e.y, e.z})
        end)
      end)
  end

  @doc """
  Put the new vehicle `record` in the section, a boat unless a block or an
  entity it collides with is in its box (`noCollision`): `{:ok, state}` or
  `{:error, :boat_occupied}`.
  """
  def place(state, %{type: type, x: x, y: y, z: z} = record) do
    with true <- not Boat.boat?(type) or free?(state, record, {x, y, z}),
         {:ok, store, _} <- Store.create_record(state.entities.store, state.key, record) do
      {:ok, put_entities(state, store)}
    else
      {:error, _} = error -> error
      _ -> {:error, :boat_occupied}
    end
  end

  defp free?(state, record, {x, y, z} = at) do
    {:ok, body} = Body.restore(record)
    around = near(state, [{nil, %{entity: %{x: x, y: y, z: z}, body: body}}])
    extra = Kernel.extra(for(%{box: box} <- around, do: box), border(state))
    context = CollisionContext.entity(y, false)

    match?(
      {:ok, false},
      Kernel.colliding?(View.new(state.dimension), Body.box(body, at), context, extra, at)
    )
  end

  def border(state), do: Clock.border_snapshot(state.dimension)

  @doc "The vehicles `ids` have ticked now."
  def simulated(state, ids) do
    put_in(
      state.entities.store,
      Store.mark_simulated(state.entities.store, ids, state.game_tick)
    )
  end

  @doc """
  The steps of `moved` (`{id, entry, position, body}`) that changed anything,
  routed, through the portals they reach.
  """
  def route(state, moved) do
    steps =
      for {id, %{entity: e} = entry, position, body} <- moved,
          body != entry.body or position != {e.x, e.y, e.z},
          do: %{id: id, revision: entry.revision, position: position, body: body}

    # No portal takes who rides (`Entity.canUsePortal`).
    {carried, steps} = Enum.split_with(steps, &Body.carried?(&1.body))
    {steps, state} = Valimc.World.Section.Items.portal_contacts(state, steps)
    Plans.route_bodies(state, carried ++ steps)
  end

  @doc """
  The boxes vehicle `id` (`entry`) cannot pass on its way by `motion`
  (`canVehicleCollide`): the living entities, players and vehicles around it
  but its own riders.
  """
  def solids_around(state, id, %{body: body} = entry, motion),
    do:
      for(
        %{rides: nil, box: box} <-
          near(state, [{id, %{entry | body: %{body | velocity: motion}}}]),
        do: box
      )

  @doc """
  The living entities, players and vehicles of other owners around
  `vehicles`, those riding one of them named with its index: `%{position,
  box, vehicle, boards, rides, living, boat, ref}`, `boards` whether
  `boards?.(body)` lets one of the section get in and `ref` `{section key,
  id}` or `:player`. When `carts` is false, for minecarts to meet, they are
  left out and the armour `stand`s, which only those meet, are among them.
  """
  def near(state, vehicles, boards? \\ fn _ -> false end, carts \\ true) do
    ticking = MapSet.new(vehicles, &elem(&1, 0))
    areas = areas(vehicles)

    rides =
      for {{_, %{body: body}}, i} <- Enum.with_index(vehicles),
          uuid <- CarriedBoats.together(state, body),
          into: %{},
          do: {uuid, i}

    entries =
      for {key, id, %{entity: e, body: body}, position, box} <-
            around(state, areas, [:mob, :object]),
          met?(body, carts) and not MapSet.member?(ticking, id) do
        %{
          position: position,
          box: box,
          vehicle: elem(Body.riding(body), 0) != [],
          boards: key == state.key and boards?.(body),
          rides: rides[e.uuid],
          living: mob?(body) and body.type != @stand,
          boat: not mob?(body) and Boat.boat?(body.type),
          stand: body.type == @stand,
          ref: {key, id}
        }
      end

    players =
      for %{uuid: uuid, position: {x, y, z}, box: box} <- state.player_bodies,
          Enum.any?(areas, &Box.intersects?(&1, box)) do
        # A player's own client pushes it.
        %{
          position: {x * 1.0, y * 1.0, z * 1.0},
          box: box,
          vehicle: false,
          boards: false,
          rides: rides[uuid],
          living: true,
          boat: false,
          stand: false,
          ref: :player
        }
      end

    entries ++ players
  end

  @doc "Where each of `vehicles` may meet something this tick."
  def areas(vehicles) do
    for {_, %{entity: e, body: body}} <- vehicles do
      {vx, vy, vz} = body.velocity
      {x0, y0, z0, x1, y1, z1} = Body.box(body, {e.x, e.y, e.z})
      {dx, dy, dz} = {abs(vx) + 1.0, abs(vy) + 2.0, abs(vz) + 1.0}
      {x0 - dx, y0 - dy, z0 - dz, x1 + dx, y1 + dy, z1 + dz}
    end
  end

  @doc "The group's entities of `kinds` in `areas`: `{section key, id, entry, position, box}`."
  def around(state, areas, kinds) do
    chunks =
      for {x0, _, z0, x1, _, z1} <- areas,
          {cx0, cz0} = Grid.chunk_key(x0 - @halo, z0 - @halo),
          {cx1, cz1} = Grid.chunk_key(x1 + @halo, z1 + @halo),
          cx <- cx0..cx1,
          cz <- cz0..cz1,
          into: MapSet.new(),
          do: {cx, cz}

    for {key, store} <- stores_of(state, chunks),
        kind <- kinds,
        {id, %{entity: e, body: body} = entry} <-
          Enum.sort(Spatial.in_chunks(store.spatial, store.entries, chunks, kind)),
        position = {e.x * 1.0, e.y * 1.0, e.z * 1.0},
        box = Body.box(body, position),
        Enum.any?(areas, &Box.intersects?(&1, box)),
        do: {key, id, entry, position, box}
  end

  defp mob?(%NativeBody{}), do: true
  defp mob?(_body), do: false

  defp met?(%NativeBody{alive: alive, type: @stand} = body, carts),
    do: alive and not carts and not body.no_gravity and body.data[:marker] != true

  defp met?(%NativeBody{alive: alive, type: type}, _carts),
    do: alive and type not in @unpushable

  defp met?(body, carts), do: Body.vehicle?(body) and (carts or Boat.boat?(body.type))

  @doc "What broke drops, and is gone: `broken` is `[{id, entry}]`."
  def break(state, broken) do
    for {id, entry} <- broken, reduce: state do
      acc ->
        change = {:break, Valimc.Entity.Vehicle.drops(entry.body)}
        change_group_entry(acc, acc.key, acc.entities.store, id, change)
    end
  end

  @doc "`ejectPassengers` of the vehicle `entry` at `position`."
  def eject(state, %{body: %{passengers: []}}, _position), do: state

  def eject(state, %{body: %{passengers: riders} = body} = entry, position) do
    %{width: width, height: height} = EntityTypes.fetch(body.type)

    left = %{
      gone: false,
      vehicle: entry.entity.uuid,
      position: position,
      size: {width, height},
      way: Valimc.Entity.Vehicle.way(body)
    }

    Riding.strand(state, riders, left)
  end

  def sound(state, entry, position, name, volume, pitch, source \\ "neutral"),
    do:
      Shots.projectile_effect(
        state,
        entry,
        {:sound, name, source, position, volume, pitch}
      )

  def event(state, entry, position, event),
    do: Shots.projectile_effect(state, entry, {:event, event, position})

  @doc """
  What `outcome` left around the vehicle `entry` at `position`: what is
  `heard` of its burning, its splash, the honey it slid down, and the pushes of those `met` (a tuple of
  `near/4`'s).
  """
  def effects(state, entry, position, outcome, met) do
    outcome
    |> Valimc.World.Loose.effects(position, "neutral")
    |> Enum.reduce(state, &Shots.projectile_effect(&2, entry, &1))
    |> heard([{entry, position, outcome.heard}])
    |> pushes(outcome.pushed, met)
  end

  @doc """
  What the burning of `{entry, position, met}` met: the powder snow it melted
  and its sounds (`Section.Items.burning/5`).
  """
  def heard(state, rows) do
    Enum.reduce(rows, state, fn {entry, position, met}, state ->
      {doused, sounds} = Enum.split_with(met, &is_tuple/1)

      state
      |> Items.douse(doused)
      |> Items.burning(entry, position, sounds, "neutral")
    end)
  end

  defp pushes(state, pushed, met) do
    for {i, impulse} <- pushed, reduce: state do
      acc ->
        case elem(met, i).ref do
          {_, id} -> push(acc, id, impulse)
          :player -> acc
        end
    end
  end

  @doc "`Entity.push` of the group's entity `id`."
  def push(state, id, impulse) do
    case group_entry(state, id) do
      {key, store, entry} ->
        change_group_entry(state, key, store, id, Explosion.change(entry, {:push, impulse}))

      _ ->
        state
    end
  end
end
