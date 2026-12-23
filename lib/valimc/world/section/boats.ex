defmodule Valimc.World.Section.Boats do
  @moduledoc """
  The section's boats and rafts (`AbstractBoat.tick`, VMC-046a1): one kernel
  call (`Physics.Kernel.boats/5`) ticks them all among the mobs, players and
  other boats near them, then what their ticks did applies here: their steps,
  what broke, their sounds, the lily pads they broke, their pushes and the
  mobs that got in (VMC-046a2, `Section.Riding`). Runs before the section's
  mobs, for which `solids/1` gives the boats' boxes.
  """
  import Valimc.World.Section
  alias Valimc.Data.{EntityTypes, Grid}
  alias Valimc.Entity.{Boat, Body, NativeBody, Spatial, Store, Vehicle}
  alias Valimc.Physics.{CollisionContext, Kernel}
  alias Valimc.World.{Clock, Explosion, RainQuery, View}
  alias Valimc.World.Section.{Items, Plans, Riding, Rules, Shots}

  # Living types no boat meets (`isPushable` false).
  @unpushable ["minecraft:bat", "minecraft:armor_stand"]
  # How far past a boat's box and motion the entities it may meet are read.
  @halo 5.0

  @doc "One tick of the section's simulated boats, then who rides them."
  def tick(state) do
    store = state.entities.store

    # Boats are solid: a section without solid entities has none.
    if map_size(store.spatial.solids) == 0 or write_busy(state) != nil do
      Riding.sync(state)
    else
      boats =
        for {id, %{body: %Body{type: type}} = entry} <-
              Enum.sort(Store.in_chunks(store, state.tickets.simulated, :object)),
            Boat.boat?(type),
            not Store.simulated?(entry, state.game_tick),
            do: {id, entry}

      if boats == [], do: Riding.sync(state), else: step(state, boats)
    end
  end

  @doc "The boxes of the group's boats, which its mobs cannot walk through."
  def solids(state) do
    for {_, store} <- group_stores(state),
        {id, box} <- store.spatial.solids,
        match?(%{body: %Body{}}, store.entries[id]),
        do: box
  end

  @doc """
  Put the new boat `record` in the section unless a block, or an entity it
  collides with, is in its box (`noCollision`): `{:ok, state}` or `{:error,
  :boat_occupied}`.
  """
  def place(state, %{x: x, y: y, z: z} = record) do
    {:ok, body} = Body.restore(record)
    box = Body.box(body, {x, y, z})
    around = near(state, [{nil, %{entity: %{x: x, y: y, z: z}, body: body}}])
    solids = for %{box: other} <- around, do: other
    extra = Kernel.extra(solids, Clock.border_snapshot(state.dimension))
    context = CollisionContext.entity(y, false)

    with {:ok, false} <-
           Kernel.colliding?(View.new(state.dimension), box, context, extra, {x, y, z}),
         {:ok, store, _} <- Store.create_record(state.entities.store, state.key, record) do
      {:ok, put_entities(state, store)}
    else
      {:error, _} = error -> error
      _ -> {:error, :boat_occupied}
    end
  end

  defp step(state, boats) do
    view = View.new(state.dimension)
    near = near(state, boats)

    {:ok, results} =
      Kernel.boats(
        view,
        for({_, %{entity: e, body: body}} <- boats, do: input(body, {e.x, e.y, e.z})),
        near,
        Clock.border_snapshot(state.dimension),
        state.dimension == :the_nether
      )

    ticked = Enum.zip_with(boats, results, &result(&1, &2, view))

    state =
      put_in(
        state.entities.store,
        Store.mark_simulated(
          state.entities.store,
          Enum.map(boats, &elem(&1, 0)),
          state.game_tick
        )
      )

    state =
      for {:broken, id, entry, _} <- ticked, reduce: state do
        acc ->
          change = {:break, Boat.drops(entry.body)}
          change_group_entry(acc, acc.key, acc.entities.store, id, change)
      end

    steps =
      for {:moved, id, %{entity: e} = entry, position, body, _} <- ticked,
          body != entry.body or position != {e.x, e.y, e.z},
          do: %{id: id, revision: entry.revision, position: position, body: body}

    # A vehicle with riders takes no portal yet (VMC-046a4).
    {ridden, steps} = Enum.split_with(steps, &(&1.body.passengers != []))
    {steps, state} = Items.portal_contacts(state, steps)
    state = Plans.route_bodies(state, Enum.sort_by(ridden ++ steps, & &1.id))
    met = List.to_tuple(near)

    {state, boarding} =
      Enum.reduce(ticked, {state, []}, fn
        {:moved, id, entry, position, body, outcome}, {acc, boarding} when outcome != nil ->
          acc =
            acc
            |> effects(entry, position, outcome, met)
            |> paddle(entry, position, body)
            |> eject(entry, position, outcome.ejects)

          {acc, boarding ++ for(i <- outcome.boarded, do: {elem(elem(met, i).ref, 1), id})}

        _, acc ->
          acc
      end)

    Riding.sync(state, boarding)
  end

  defp input(body, at) do
    driven = Riding.driver(body.passengers) != nil
    moves = if body.ride, do: body.ride.moves, else: []
    Boat.input(body, at, length(body.passengers), driven, moves)
  end

  # `ejectPassengers` of a boat too long under water.
  defp eject(state, %{body: %{passengers: riders} = body} = entry, position, true)
       when riders != [] do
    %{width: width, height: height} = EntityTypes.fetch(body.type)
    left = %{gone: false, vehicle: entry.entity.uuid, position: position, size: {width, height}}
    Riding.strand(state, riders, left)
  end

  defp eject(state, _entry, _position, _ejects), do: state

  # The strokes of paddles that move (`AbstractBoat.tick`), as they pass the
  # water or the ground.
  defp paddle(state, %{body: %{data: before}} = entry, {x, y, z}, %{yaw: yaw, data: data}) do
    name =
      cond do
        data.status in [:in_water, :under_water, :under_flowing_water] ->
          "minecraft:entity.boat.paddle_water"

        data.status == :on_land ->
          "minecraft:entity.boat.paddle_land"

        true ->
          nil
      end

    for side <- Boat.strokes(before.strokes, data.paddles), name != nil, reduce: state do
      acc ->
        turn = yaw * :math.pi() / 180
        {dx, dz} = {:math.cos(turn), :math.sin(turn)}
        {dx, dz} = if side == 1, do: {-dx, -dz}, else: {dx, dz}
        at = {x + dx, y, z + dz}
        pitch = 0.8 + 0.4 * :rand.uniform()
        Shots.projectile_effect(acc, entry, {:sound, name, "neutral", at, 1.0, pitch})
    end
  end

  # A boat the kernel cannot step (a chunk it cannot read) stays where it is.
  defp result({id, %{entity: e, body: body} = entry}, {:ok, boat, outcome}, view) do
    {_, y, _} = at = boat.position
    top = y + EntityTypes.fetch(body.type).height
    rain = fn -> RainQuery.sample(at, top, view) == {:ok, true} end

    case Boat.tick(body, boat, outcome, rain) do
      {:ok, body} -> {:moved, id, entry, boat.position, body, outcome}
      :broken -> {:broken, id, entry, {e.x, e.y, e.z}}
    end
  end

  defp result({id, %{entity: e, body: body} = entry}, _fault, _view) do
    ride = %{first: {e.x * 1.0, e.y * 1.0, e.z * 1.0}, moves: [], eye_water: false}
    body = %{body | data: Vehicle.wear(body.data), ride: ride}
    {:moved, id, entry, {e.x, e.y, e.z}, body, nil}
  end

  @doc """
  The boxes vehicle `id` (`entry`) cannot pass on its way by `motion`
  (`canVehicleCollide`): the living entities, players and boats around it
  but its own riders.
  """
  def solids_around(state, id, %{body: body} = entry, motion),
    do:
      for(
        %{rides: nil, box: box} <-
          near(state, [{id, %{entry | body: %{body | velocity: motion}}}]),
        do: box
      )

  # The living entities, players and boats of other owners around `boats`,
  # those riding one of them named with its index.
  defp near(state, boats) do
    ticking = MapSet.new(boats, &elem(&1, 0))

    rides =
      for {{_, %{body: %{passengers: riders}}}, i} <- Enum.with_index(boats),
          {uuid, _, _} <- riders,
          into: %{},
          do: {uuid, i}

    areas =
      for {_, %{entity: e, body: body}} <- boats do
        {vx, vy, vz} = body.velocity
        {x0, y0, z0, x1, y1, z1} = Body.box(body, {e.x, e.y, e.z})
        {dx, dy, dz} = {abs(vx) + 1.0, abs(vy) + 2.0, abs(vz) + 1.0}
        {x0 - dx, y0 - dy, z0 - dz, x1 + dx, y1 + dy, z1 + dz}
      end

    chunks =
      for {x0, _, z0, x1, _, z1} <- areas,
          {cx0, cz0} = Grid.chunk_key(x0 - @halo, z0 - @halo),
          {cx1, cz1} = Grid.chunk_key(x1 + @halo, z1 + @halo),
          cx <- cx0..cx1,
          cz <- cz0..cz1,
          into: MapSet.new(),
          do: {cx, cz}

    entries =
      for {key, store} <- group_stores(state),
          kind <- [:mob, :object],
          {id, %{entity: e, body: body}} <-
            Enum.sort(Spatial.in_chunks(store.spatial, store.entries, chunks, kind)),
          met?(body) and not MapSet.member?(ticking, id),
          position = {e.x * 1.0, e.y * 1.0, e.z * 1.0},
          box = Body.box(body, position),
          Enum.any?(areas, &Valimc.Data.Box.intersects?(&1, box)) do
        %{
          position: position,
          box: box,
          vehicle: elem(Body.riding(body), 0) != [],
          boards: key == state.key and boards?(body),
          rides: rides[e.uuid],
          boat: match?(%Body{}, body),
          ref: {key, id}
        }
      end

    players =
      for %{uuid: uuid, position: {x, y, z}, box: box} <- state.player_bodies,
          Enum.any?(areas, &Valimc.Data.Box.intersects?(&1, box)) do
        # A player's own client pushes it.
        %{
          position: {x * 1.0, y * 1.0, z * 1.0},
          box: box,
          vehicle: false,
          boards: false,
          rides: rides[uuid],
          boat: false,
          ref: :player
        }
      end

    entries ++ players
  end

  defp met?(%NativeBody{alive: alive, type: type}), do: alive and type not in @unpushable
  defp met?(%Body{type: type}), do: Boat.boat?(type)

  # A mob a boat may pick up (`AbstractBoat.tick`), all boats being as wide.
  @wide EntityTypes.fetch("minecraft:oak_boat").width

  defp boards?(%NativeBody{alive: true, type: type, dimensions: {width, _, _}} = body),
    do:
      width < @wide and elem(Body.riding(body), 1) == nil and
        not EntityTypes.tag?(type, "cannot_be_pushed_onto_boats")

  defp boards?(_body), do: false

  defp effects(state, entry, position, outcome, met) do
    sound = fn state, name, volume, pitch ->
      Shots.projectile_effect(state, entry, {:sound, name, "neutral", position, volume, pitch})
    end

    event = fn state, event ->
      Shots.projectile_effect(state, entry, {:event, event, position})
    end

    state =
      case outcome.splash do
        nil ->
          state

        # `Entity.doWaterSplashEffect` of an entity nobody controls.
        {x, y, z} ->
          volume = min(1.0, :math.sqrt(x * x * 0.2 + y * y + z * z * 0.2) * 0.2)
          pitch = 1.0 + (:rand.uniform() - :rand.uniform()) * 0.4
          sound.(state, "minecraft:entity.generic.splash", volume, pitch)
      end

    state =
      case outcome.bubbles do
        nil -> state
        true -> event.(state, 71)
        false -> event.(state, 72)
      end

    # `HoneyBlock.maybeDoSlideEffects`.
    state =
      if outcome.slid and :rand.uniform(5) == 1,
        do: sound.(state, "minecraft:block.honey_block.slide", 1.0, 1.0),
        else: state

    state = if outcome.slid and :rand.uniform(5) == 1, do: event.(state, 53), else: state

    breaks =
      for pad <- outcome.pads,
          block = read_block(state, pad),
          block != nil,
          do: {:edit, pad, block, nil, nil, [:drops]}

    state =
      if breaks == [], do: state, else: elem(Rules.rule_run(state, %{actions: breaks}), 0)

    for {i, impulse} <- outcome.pushed, reduce: state do
      acc ->
        with {_, id} <- elem(met, i).ref,
             {key, store, entry} <- group_entry(acc, id) do
          change_group_entry(acc, key, store, id, Explosion.change(entry, {:push, impulse}))
        else
          _ -> acc
        end
    end
  end
end
