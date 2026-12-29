defmodule Valimc.World.Section.Carts do
  @moduledoc """
  The section's minecarts (`AbstractMinecart.tick`, VMC-046b2): one kernel
  call (`Physics.Kernel.carts/6`) ticks them all, in the order of their ids,
  along the rails of the section's block rules and among the entities near
  them (`Section.Vehicles`). What their ticks did applies here: their steps,
  what broke, the pushes, the riders an activator rail throws out, and a
  fall's damage to who sat through it.

  A minecart of the group that does not tick with them (another section's, or
  one that has ticked) still couples with them: it is a `guest` of the call,
  which stands still and takes only its new speed.

  A TNT minecart that goes off explodes once all have ticked (VMC-046b3), and
  a command block minecart on an activator rail runs its command
  (`Section.CommandCarts`).

  A detector rail feels them through `contacts/2`; what a comparator beside
  one reads is `signal_at/2`.
  """
  import Valimc.World.Section
  alias Valimc.Blocks.Redstone
  alias Valimc.Data.{Box, EntityTypes}
  alias Valimc.Entity.{Body, Cart, Spatial, Store, Vehicle}
  alias Valimc.Physics.Kernel
  alias Valimc.World.{Attributes, BlockRules, Explosion, GameRules, RainQuery, View}
  alias Valimc.World.Section.{Cargo, CommandCarts, Riding, Rules, Shots, Vehicles}

  @doc """
  One tick of `carts` (`[{id, entry}]`): `{state, boarding}`, the mobs and
  boats that get in as `[{id, cart}]`.
  """
  def tick(state, []), do: {state, []}

  def tick(state, carts) do
    view = View.new(state.dimension)
    guests = guests(state, carts)
    near = Vehicles.near(state, carts, &boards?/1, false)

    inputs =
      for({_, entry} <- carts, do: input(state, entry, false)) ++
        for {_, entry} <- guests, do: input(state, entry, true)

    {:ok, results} =
      Kernel.carts(
        BlockRules.native(),
        view,
        inputs,
        near,
        Vehicles.border(state),
        Attributes.fast_lava?(state.dimension)
      )

    {results, coupled} = Enum.split(results, length(carts))
    explodes = GameRules.get(:tnt_explodes)
    melts = GameRules.get(:mob_griefing)
    ticked = Enum.zip_with(carts, results, &result(&1, &2, view, {explodes, melts}))

    state =
      state
      |> Vehicles.simulated(Enum.map(carts, &elem(&1, 0)))
      |> Vehicles.heard(for {:broken, _, entry, at, heard} <- ticked, do: {entry, at, heard})
      |> Vehicles.break(for {:broken, id, entry, _, _} <- ticked, do: {id, entry})
      |> Vehicles.route(
        for {:moved, id, entry, position, body, _} <- ticked, do: {id, entry, position, body}
      )

    state =
      for {{id, %{body: body}}, {:ok, cart, _}} <- Enum.zip(guests, coupled),
          cart.velocity != body.velocity,
          reduce: state,
          do: (acc -> Vehicles.push(acc, id, sub(cart.velocity, body.velocity)))

    met = List.to_tuple(near)

    {state, boarding} =
      Enum.reduce(ticked, {state, []}, &did(&1, &2, met, explodes))

    state = ticked |> Enum.reduce(state, &ended/2) |> filled(ticked)
    {Vehicles.rest(state, for(tick <- ticked, id = still(tick), do: id)), boarding}
  end

  # The minecart whose tick did nothing at all, if it did (`Vehicles.route/2`
  # keeps what is equal: a -0.0 speed is 0.0).
  defp still(
         {:moved, id, %{entity: %{x: x, y: y, z: z}, body: %{passengers: []} = before}, at, body,
          %{
            heard: [],
            fell: [],
            activated: nil,
            lava: false,
            slid: false,
            splash: nil,
            bubbles: [],
            pushed: [],
            boarded: []
          } = outcome}
       )
       when at == {x, y, z} and body == before,
       do: if(Enum.all?(outcome.touched, &untouched?/1), do: id)

  defp still(_ticked), do: nil

  defp untouched?(%{active: false, immediate: [], steps: steps}),
    do: Enum.all?(steps, &(&1 == []))

  defp untouched?(_touched), do: false

  # A comparator that reads a chest minecart on a detector rail opens it, and
  # its loot rolls (`AbstractMinecartContainer.getItem`).
  defp filled(state, ticked) do
    sealed =
      for {:moved, id, _, position, %{data: %{loot_table: table}} = body, _} <- ticked,
          table != nil,
          do: {id, Body.box(body, position)}

    with [_ | _] <- sealed, [_ | _] = rails <- Rules.compared_rails(state) do
      for {id, box} <- sealed,
          Enum.any?(rails, &Box.intersects?(searched(&1), box)),
          reduce: state,
          do: (state -> Cargo.unpack(state, {state.key, id}, 0.0))
    else
      _ -> state
    end
  end

  defp did({:moved, id, entry, position, body, outcome}, {acc, boarding}, met, explodes)
       when outcome != nil do
    acc =
      acc
      |> Vehicles.effects(entry, position, outcome, met)
      |> landed(entry, outcome.fell)
      |> activated(entry, position, body, outcome.activated)
      |> CommandCarts.activated(id, outcome.activated)
      |> lit(id, position, explodes)

    {acc, boarding ++ for(i <- outcome.boarded, do: {elem(elem(met, i).ref, 1), id})}
  end

  defp did(_, acc, _met, _explodes), do: acc

  # `MinecartTNT.primeFuse`'s: its clients light it too.
  defp lit(state, id, position, explodes) do
    case state.entities.store.entries[id] do
      %{body: %{data: %{lit: true} = data} = body} = entry ->
        body = %{body | data: %{data | lit: false}}
        state = put_entities(state, Store.change_body(state.entities.store, id, body))

        if explodes do
          state
          |> Vehicles.event(entry, position, 70)
          |> Vehicles.sound(entry, position, "minecraft:entity.tnt.primed", 1.0, 1.0, "block")
        else
          state
        end

      _ ->
        state
    end
  end

  # `MinecartTNT.explode`: it goes, then all around it feels it.
  defp ended({:explodes, id, entry, position, speed2, primed}, state) do
    power = Cart.power(entry.body.data, speed2, :rand.uniform())
    explosion = Explosion.minecart(position, power, primed, entry.body.data.lit_by)
    explosion = %{explosion | wet: entry.body.data.wet, silent: Body.silent?(entry.body)}
    ended({:gone, id}, state) |> Shots.explode(explosion)
  end

  defp ended({:gone, id}, state),
    do: change_group_entry(state, state.key, state.entities.store, id, :remove)

  defp ended(_, state), do: state

  @doc """
  The boxes of the minecarts around the section, which crowd the mobs among
  them, as they stand once the group's have moved in this tick.
  """
  def boxes(state) do
    Enum.flat_map(near_fleet(state), fn {key, store} ->
      Rules.once({:cart_boxes, key}, fn -> boxes_of(store) end)
    end)
  end

  defp boxes_of(store) do
    for id <- Valimc.Entity.Spatial.vehicles(store.spatial),
        %{entity: e, body: %Body{} = body} <- [store.entries[id]],
        Cart.cart?(body.type),
        do: Body.box(body, {e.x, e.y, e.z})
  end

  # The group's other minecarts these may couple with.
  defp guests(state, carts) do
    ticking = MapSet.new(carts, &elem(&1, 0))

    if Enum.all?(near_fleet(state), fn {key, store} ->
         map_size(store.spatial.vehicles) <= if(key == state.key, do: length(carts), else: 0)
       end) do
      []
    else
      for {_, id, %{body: %Body{type: type}} = entry, _, _} <-
            Vehicles.around(state, Vehicles.areas(carts), [:object]),
          Cart.cart?(type) and not MapSet.member?(ticking, id),
          do: {id, entry}
    end
  end

  defp input(state, %{entity: e, body: body}, guest) do
    body
    |> Cart.input({e.x, e.y, e.z}, signal(body), intent(state, body.passengers))
    |> Map.put(:guest, guest)
  end

  # Where the player who rides first wants to go.
  defp intent(state, [{uuid, _, :player} | _]),
    do: Enum.find_value(state.player_bodies, &(&1.uuid == uuid && &1.intent))

  defp intent(_state, _passengers), do: nil

  # What a comparator reads of a container, nil before its loot is rolled.
  defp signal(%{type: type, data: %{items: items, loot_table: nil}}),
    do: Redstone.container_signal(Map.values(items), Vehicle.slots(type))

  defp signal(_body), do: nil

  # A minecart the kernel cannot step (a chunk it cannot read) stays there.
  defp result({id, %{body: body} = entry}, {:ok, cart, outcome}, view, {explodes, melts}) do
    {_, y, _} = at = cart.position
    top = y + EntityTypes.fetch(body.type).height
    rain = fn -> RainQuery.sample(at, top, view) == {:ok, true} end

    case Cart.tick(body, cart, outcome, rain, explodes, melts) do
      {:ok, body, heard} ->
        {:moved, id, entry, cart.position, body, Map.put(outcome, :heard, heard)}

      {:broken, heard} ->
        {:broken, id, entry, cart.position, heard}

      {:explodes, speed2, primed} ->
        {:explodes, id, entry, cart.position, speed2, primed}

      :gone ->
        {:gone, id}
    end
  end

  defp result({id, %{entity: e, body: body} = entry}, _fault, _view, _explodes),
    do: {:moved, id, entry, {e.x, e.y, e.z}, %{body | data: Vehicle.wear(body.data)}, nil}

  # What a moving minecart takes in (`pushAndPickupEntities`).
  defp boards?(%{alive: true, type: type} = body),
    do: type != "minecraft:iron_golem" and elem(Body.riding(body), 1) == nil

  # So it takes a boat, with who is in it (VMC-046g).
  defp boards?(%Body{mount: mount, data: %{paddles: _}}), do: mount == nil
  defp boards?(_body), do: false

  # `Entity.propagateFallToPassengers`.
  defp landed(state, %{body: %{passengers: riders}}, fell),
    do: Enum.reduce(fell, state, &Riding.landed(&2, riders, &1))

  # `Minecart.activateMinecart` with power.
  defp activated(state, entry, position, %{type: type} = body, true) do
    if Cart.seats(type) > 0,
      do:
        Vehicles.eject(
          state,
          %{entry | body: %{body | passengers: entry.body.passengers}},
          position
        ),
      else: state
  end

  defp activated(state, _entry, _position, _body, _power), do: state

  @doc """
  The spawner minecart `id` counts down to `delay`; one that `restarted` tells
  its clients (`MinecartSpawner`'s event 1). Unwritten while a plan holds the
  store: it counts that tick again.
  """
  def counted(state, id, delay, restarted) do
    with nil <- write_busy(state),
         %{entity: e, body: %{data: %{delay: _} = data} = body} = entry <-
           state.entities.store.entries[id] do
      body = %{body | data: %{data | delay: delay}}
      state = put_entities(state, Store.change_body(state.entities.store, id, body))
      if restarted, do: Vehicles.event(state, entry, {e.x, e.y, e.z}, 1), else: state
    else
      _ -> state
    end
  end

  @doc """
  The minecarts as redstone's contacts see them, `{low, high, {:cart, nil |
  {:container, signal}}}`: the section's `:own`, those of them that may press what
  they did not a tick ago (`:unsettled`, `Vehicles.settled?/2`), those `:beside` it in
  its group (one over the border may stand on a rail here), or those `{:near,
  cells}`, within four blocks of one of them.
  """
  def contacts(state, which) do
    stores =
      if which in [:own, :unsettled],
        do: [{state.key, state.entities.store}],
        else: near_fleet(state)

    for {key, store} <- stores,
        which != :beside or key != state.key,
        id <- Spatial.vehicles(store.spatial),
        which != :unsettled or not Vehicles.settled?(state, id),
        %{entity: e, body: %{type: type} = body} <- [store.entries[id]],
        Cart.cart?(type),
        near?(which, e) do
      {x0, y0, z0, x1, y1, z1} = Body.box(body, {e.x * 1.0, e.y * 1.0, e.z * 1.0})
      {{x0, y0, z0}, {x1, y1, z1}, {:cart, carried(body)}}
    end
  end

  defp near?({:near, cells}, %{x: ex, y: ey, z: ez}),
    do:
      Enum.any?(cells, fn {x, y, z} -> abs(ex - x) < 5 and abs(ey - y) < 5 and abs(ez - z) < 5 end)

  defp near?(_which, _entity), do: true

  # One whose loot is not rolled reads as empty until its tick rolls it.
  defp carried(%{data: %{items: _}} = body), do: {:container, signal(body) || 0}
  defp carried(%{data: %{successes: successes}}), do: {:command, successes}
  defp carried(_body), do: nil

  @doc """
  What a comparator reads of the minecarts on the detector rail at `cell`
  (`DetectorRailBlock.getAnalogOutputSignal`): the first command block's
  successes, else the first container's contents.
  """
  def signal_at(contacts, cell) do
    area = searched(cell)

    signals =
      for {{x0, y0, z0}, {x1, y1, z1}, {:cart, {_, _} = signal}} <- contacts,
          Box.intersects?(area, {x0, y0, z0, x1, y1, z1}),
          do: signal

    with nil <- List.keyfind(signals, :command, 0),
         nil <- List.keyfind(signals, :container, 0) do
      nil
    else
      {_, signal} -> signal
    end
  end

  # `DetectorRailBlock.getSearchBB`.
  defp searched({x, y, z}), do: {x + 0.2, y * 1.0, z + 0.2, x + 0.8, y + 0.8, z + 0.8}

  defp sub({ax, ay, az}, {bx, by, bz}), do: {ax - bx, ay - by, az - bz}
end
