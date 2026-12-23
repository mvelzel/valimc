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

  A detector rail feels them through `contacts/2`; what a comparator beside
  one reads is `signal_at/2`.
  """
  import Valimc.World.Section
  alias Valimc.Blocks.Redstone
  alias Valimc.Data.{Box, EntityTypes}
  alias Valimc.Entity.{Body, Cart, Spatial, Vehicle}
  alias Valimc.Physics.Kernel
  alias Valimc.World.{BlockRules, RainQuery, View}
  alias Valimc.World.Section.{Riding, Vehicles}

  @doc """
  One tick of `carts` (`[{id, entry}]`): `{state, boarding}`, the mobs that
  get in as `[{mob, cart}]`.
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
        state.dimension == :the_nether
      )

    {results, coupled} = Enum.split(results, length(carts))
    ticked = Enum.zip_with(carts, results, &result(&1, &2, view))

    state =
      state
      |> Vehicles.simulated(Enum.map(carts, &elem(&1, 0)))
      |> Vehicles.break(for {:broken, id, entry} <- ticked, do: {id, entry})
      |> Vehicles.route(
        for {:moved, id, entry, position, body, _} <- ticked, do: {id, entry, position, body}
      )

    state =
      for {{id, %{body: body}}, {:ok, cart, _}} <- Enum.zip(guests, coupled),
          cart.velocity != body.velocity,
          reduce: state,
          do: (acc -> Vehicles.push(acc, id, sub(cart.velocity, body.velocity)))

    met = List.to_tuple(near)

    Enum.reduce(ticked, {state, []}, fn
      {:moved, id, entry, position, body, outcome}, {acc, boarding} when outcome != nil ->
        acc =
          acc
          |> Vehicles.effects(entry, position, outcome, met)
          |> landed(entry, outcome.fell)
          |> activated(entry, position, body, outcome.activated)

        {acc, boarding ++ for(i <- outcome.boarded, do: {elem(elem(met, i).ref, 1), id})}

      _, acc ->
        acc
    end)
  end

  # The group's other minecarts these may couple with.
  defp guests(state, carts) do
    ticking = MapSet.new(carts, &elem(&1, 0))

    if Enum.all?(group_stores(state), fn {key, store} ->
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
  defp result({id, %{body: body} = entry}, {:ok, cart, outcome}, view) do
    {_, y, _} = at = cart.position
    top = y + EntityTypes.fetch(body.type).height
    rain = fn -> RainQuery.sample(at, top, view) == {:ok, true} end

    case Cart.tick(body, cart, outcome, rain) do
      {:ok, body} -> {:moved, id, entry, cart.position, body, outcome}
      :broken -> {:broken, id, entry}
    end
  end

  defp result({id, %{entity: e, body: body} = entry}, _fault, _view),
    do: {:moved, id, entry, {e.x, e.y, e.z}, %{body | data: Vehicle.wear(body.data)}, nil}

  # A mob a moving minecart takes in (`pushAndPickupEntities`).
  defp boards?(%{alive: true, type: type} = body),
    do: type != "minecraft:iron_golem" and elem(Body.riding(body), 1) == nil

  defp boards?(_body), do: false

  # `Entity.propagateFallToPassengers`.
  defp landed(state, _entry, nil), do: state
  defp landed(state, %{body: %{passengers: riders}}, fell), do: Riding.landed(state, riders, fell)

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
  The minecarts as redstone's contacts see them, `{low, high, {:cart, nil |
  {:container, signal}}}`: the section's `:own`, those `:beside` it in its
  group (one over the border may stand on a rail here), or `:all`.
  """
  def contacts(state, which \\ :all) do
    for {key, store} <- group_stores(state),
        which == :all or which == :own == (key == state.key),
        id <- Spatial.vehicles(store.spatial),
        %{entity: e, body: %{type: type} = body} <- [store.entries[id]],
        Cart.cart?(type) do
      {x0, y0, z0, x1, y1, z1} = Body.box(body, {e.x * 1.0, e.y * 1.0, e.z * 1.0})
      {{x0, y0, z0}, {x1, y1, z1}, {:cart, carried(body)}}
    end
  end

  # One whose loot is not rolled reads as empty; vanilla rolls it then.
  defp carried(%{data: %{items: _}} = body), do: {:container, signal(body) || 0}
  defp carried(_body), do: nil

  @doc "What a comparator reads of the first container minecart on the detector rail at `cell`."
  def signal_at(contacts, {x, y, z}) do
    area = {x + 0.2, y * 1.0, z + 0.2, x + 0.8, y + 0.8, z + 0.8}

    Enum.find_value(contacts, fn
      {{x0, y0, z0}, {x1, y1, z1}, {:cart, {:container, signal}}} ->
        if Box.intersects?(area, {x0, y0, z0, x1, y1, z1}), do: signal

      _ ->
        nil
    end)
  end

  defp sub({ax, ay, az}, {bx, by, bz}), do: {ax - bx, ay - by, az - bz}
end
