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
  alias Valimc.Physics.{CollisionContext, Kernel}
  alias Valimc.World.{Clock, Dimension, Explosion, View}
  alias Valimc.World.Section.{Boats, Carts, Plans, Riding, Shots}

  # Living types no vehicle meets (`isPushable` false).
  @unpushable ["minecraft:bat", "minecraft:armor_stand"]
  # How far past a vehicle's box and motion the entities it may meet are read.
  @halo 5.0

  @doc "One tick of the section's simulated vehicles, then who rides them."
  def tick(state) do
    if map_size(state.entities.store.spatial.vehicles) == 0 or write_busy(state) != nil do
      Riding.sync(state)
    else
      state = fallen_out(state)
      {boats, carts} = ticking(state)
      {state, in_boats} = Boats.tick(state, boats)
      {state, in_carts} = Carts.tick(state, carts)
      Riding.sync(state, in_boats ++ in_carts)
    end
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

  defp ticking(state) do
    store = state.entities.store

    for id <- Spatial.vehicles(store.spatial),
        %{entity: e} = entry <- [store.entries[id]],
        MapSet.member?(state.tickets.simulated, Grid.chunk_key(e.x, e.z)),
        not Store.simulated?(entry, state.game_tick) do
      {id, entry}
    end
    |> Enum.split_with(fn {_, %{body: %{type: type}}} -> Boat.boat?(type) end)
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

    {steps, state} = Valimc.World.Section.Items.portal_contacts(state, steps)
    Plans.route_bodies(state, steps)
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
  `boards?.(body)` lets a mob of the section get in and `ref` `{section key,
  id}` or `:player`. Without the minecarts when `carts` is false.
  """
  def near(state, vehicles, boards? \\ fn _ -> false end, carts \\ true) do
    ticking = MapSet.new(vehicles, &elem(&1, 0))
    areas = areas(vehicles)

    rides =
      for {{_, %{body: %{passengers: riders}}}, i} <- Enum.with_index(vehicles),
          {uuid, _, _} <- riders,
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
          boards: key == state.key and mob?(body) and boards?.(body),
          rides: rides[e.uuid],
          living: mob?(body),
          boat: not mob?(body) and Boat.boat?(body.type),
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
  What `outcome` left around the vehicle `entry` at `position`: its splash,
  the honey it slid down, and the pushes of those `met` (a tuple of
  `near/4`'s).
  """
  def effects(state, entry, position, outcome, met) do
    state
    |> splash(entry, position, outcome.splash)
    |> slide(entry, position, outcome.slid)
    |> pushes(outcome.pushed, met)
  end

  defp splash(state, _entry, _position, nil), do: state

  # `Entity.doWaterSplashEffect` of an entity nobody controls.
  defp splash(state, entry, position, {x, y, z}) do
    volume = min(1.0, :math.sqrt(x * x * 0.2 + y * y + z * z * 0.2) * 0.2)
    pitch = 1.0 + (:rand.uniform() - :rand.uniform()) * 0.4
    sound(state, entry, position, "minecraft:entity.generic.splash", volume, pitch)
  end

  defp slide(state, _entry, _position, false), do: state

  # `HoneyBlock.maybeDoSlideEffects`.
  defp slide(state, entry, position, true) do
    state =
      if :rand.uniform(5) == 1,
        do: sound(state, entry, position, "minecraft:block.honey_block.slide", 1.0, 1.0),
        else: state

    if :rand.uniform(5) == 1, do: event(state, entry, position, 53), else: state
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
