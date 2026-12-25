defmodule Valimc.World.Section.CarriedBoats do
  @moduledoc """
  Boats in minecarts (VMC-046g). An empty minecart that moves takes in a boat
  it meets as it does a mob (`Section.Carts`), with all who sit in the boat.

  The minecart's `passengers` name the boat and the boat's `mount` names the
  minecart (`Valimc.Entity.Body`); both are always in one section, as the boat
  takes the minecart's steps (`Section.Riding.rider_steps/2`). `settle/2` runs
  once the minecarts have ticked: it seats each boat and lets go of what holds
  on one side only, whatever became of the other (broken, teleported, saved
  without it), so no other code has to undo both.

  A boat in a minecart ticks as any other, from rest and without a place of
  its own: nobody steers it, it falls nowhere and no portal takes it.
  """
  import Valimc.World.Section
  alias Valimc.Entity.{Body, Cart, Spatial, Store}
  alias Valimc.Native
  alias Valimc.World.Section.{Plans, Riding}

  @still {0.0, 0.0, 0.0}

  @doc """
  Boat `id` gets into the minecart `cart`: `{:ok | :refused, state}`. With
  `force` (`/ride`) into any kind and whoever sits there.
  """
  def board(state, id, cart, force \\ false) do
    entries = state.entities.store.entries

    with %{body: %Body{data: %{paddles: _}} = boat, entity: e} <- entries[id],
         %{body: %Body{passengers: seated} = vehicle, entity: c} <- entries[cart],
         true <- Cart.cart?(vehicle.type) and not Body.carried?(boat),
         true <- force or (seated == [] and boat.mount == nil) do
      state =
        state
        |> put_body(cart, %{vehicle | passengers: seated ++ [{e.uuid, id, :boat}]})
        |> put_body(id, %{boat | mount: {c.uuid, cart}})
        |> seat(id)

      for vehicle <- [cart, id], do: Riding.boarded(state, vehicle)
      {:ok, state}
    else
      _ -> {:refused, state}
    end
  end

  @doc "Boat `id` gets out of its minecart, and stays where it is."
  def release(state, id) do
    case state.entities.store.entries[id] do
      %{body: %Body{mount: {_, cart}} = boat} ->
        state |> put_body(id, Body.alight(boat)) |> prune(cart)

      _ ->
        state
    end
  end

  @doc "After the minecarts ticked: `boarding` (`[{boat, cart}]`) get in, and every boat sits."
  def settle(state, boarding) do
    state =
      Enum.reduce(boarding, state, fn {id, cart}, state -> elem(board(state, id, cart), 1) end)

    vehicles = Spatial.vehicles(state.entities.store.spatial)
    state = Enum.reduce(vehicles, state, &prune(&2, &1))
    Enum.reduce(vehicles, state, &seat(&2, &1))
  end

  # The boats minecart `id` holds that do not name it are gone from it.
  defp prune(state, id) do
    entries = state.entities.store.entries

    with %{body: %Body{passengers: [_ | _] = seated} = body, entity: e} <- entries[id],
         true <- List.keymember?(seated, :boat, 2),
         left =
           Enum.filter(seated, fn {_, rider, kind} ->
             kind != :boat or
               match?(%{body: %{mount: {uuid, _}}} when uuid == e.uuid, entries[rider])
           end),
         true <- left != seated do
      put_body(state, id, %{body | passengers: left})
    else
      _ -> state
    end
  end

  # Where the minecart that boat `id` names has it.
  defp seat(state, id) do
    store = state.entities.store

    case store.entries[id] do
      %{body: %Body{mount: {uuid, known}} = body, entity: e} = entry ->
        cart = store.uuids[uuid]

        case store.entries[cart] do
          %{body: %Body{passengers: seated}} = vehicle ->
            cond do
              List.keymember?(seated, e.uuid, 0) -> place(state, id, entry, cart, vehicle)
              # Both came back from storage.
              known == nil -> rejoin(state, id, e.uuid, cart, vehicle.body)
              true -> put_body(state, id, Body.alight(body))
            end

          _ ->
            put_body(state, id, Body.alight(body))
        end

      _ ->
        state
    end
  end

  defp rejoin(state, id, uuid, cart, %{passengers: seated} = body),
    do: state |> put_body(cart, %{body | passengers: seated ++ [{uuid, id, :boat}]}) |> seat(id)

  defp place(state, id, %{entity: e, body: body} = entry, cart, %{entity: c, body: vehicle}) do
    at = {c.x * 1.0, c.y * 1.0, c.z * 1.0}
    to = Native.vehicle_seat(vehicle.type, body.type, at, vehicle.yaw, {0, 1})
    ride = if body.ride, do: %{body.ride | first: to, moves: []}
    next = %{body | mount: {c.uuid, cart}, ride: ride}

    if next == body and to == {e.x, e.y, e.z} do
      state
    else
      step = %{id: id, revision: entry.revision, position: to, body: next}
      Plans.route_bodies(state, [step])
    end
  end

  @doc "`boat` as its tick begins (`Entity.rideTick`, `boardingCooldown`)."
  def rest(%Body{mount: nil} = boat), do: boat

  def rest(%Body{mount: {_, _}} = boat),
    do: %{boat | velocity: @still, data: %{boat.data | fall: 0.0}}

  def rest(%Body{mount: ticks} = boat), do: %{boat | mount: if(ticks > 1, do: ticks - 1)}

  @doc """
  Who else is on the vehicle `body` rides or carries, however deep, by uuid:
  they neither push nor block each other (`isPassengerOfSameVehicle`).
  """
  def together(_state, %Body{passengers: [], mount: mount}) when not is_tuple(mount), do: []

  def together(state, %Body{passengers: seated, mount: mount}) do
    entries = state.entities.store.entries
    own = for {uuid, _, _} = rider <- seated, u <- [uuid | on(entries, rider)], do: u

    case mount do
      {uuid, cart} -> [uuid | own ++ on(entries, {uuid, cart, :boat})]
      _ -> own
    end
  end

  defp on(entries, {_, id, :boat}) do
    case entries[id] do
      %{body: %Body{passengers: seated}} -> for {uuid, _, _} <- seated, do: uuid
      _ -> []
    end
  end

  defp on(_entries, _rider), do: []

  @doc "Those who ride the vehicle `body`, with those in a boat it carries after the boat."
  def aboard(entries, %Body{passengers: seated}) do
    Enum.flat_map(seated, fn
      {_, id, :boat} = rider ->
        case entries[id] do
          %{body: %Body{} = boat} -> [rider | boat.passengers]
          _ -> []
        end

      rider ->
        [rider]
    end)
  end

  defp put_body(state, id, body),
    do: put_entities(state, Store.change_body(state.entities.store, id, body))
end
