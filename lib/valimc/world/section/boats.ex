defmodule Valimc.World.Section.Boats do
  @moduledoc """
  The section's boats and rafts (`AbstractBoat.tick`, VMC-046a1): one kernel
  call (`Physics.Kernel.boats/5`) ticks them all among the entities near them
  (`Section.Vehicles`), then what their ticks did applies here: their steps,
  what broke, their sounds, the lily pads they broke, their pushes and the
  mobs that got in (VMC-046a2, `Section.Riding`). Runs before the section's
  mobs, for which `solids/1` gives the boats' boxes.
  """
  import Valimc.World.Section
  alias Valimc.Data.EntityTypes
  alias Valimc.Entity.{Boat, Body, Vehicle}
  alias Valimc.Physics.Kernel
  alias Valimc.World.{Attributes, RainQuery, View}
  alias Valimc.World.Section.{BoatLeads, CarriedBoats, Riding, Rules, Vehicles}

  @doc """
  One tick of `boats` (`[{id, entry}]`): `{state, boarding}`, the mobs that
  get in as `[{mob, boat}]`.
  """
  def tick(state, []), do: {state, []}

  def tick(state, boats) do
    view = View.new(state.dimension)
    near = Vehicles.near(state, boats, &boards?/1)
    was = Map.new(boats)
    boats = for {id, entry} <- boats, do: {id, %{entry | body: CarriedBoats.rest(entry.body)}}
    {state, boats, leads} = BoatLeads.hold(state, boats)

    {:ok, results} =
      Kernel.boats(
        view,
        for(
          {id, %{entity: e, body: body}} <- boats,
          do: input(body, {e.x, e.y, e.z}, leads[id])
        ),
        near,
        Vehicles.border(state),
        Attributes.fast_lava?(state.dimension)
      )

    melts = Valimc.World.GameRules.get(:mob_griefing)
    ticked = Enum.zip_with(boats, results, &result(&1, &2, view, melts))

    {ticked, state} =
      if leads == %{},
        do: {ticked, state},
        else: Enum.map_reduce(Enum.zip(ticked, results), state, &led(&1, &2, leads))

    state =
      state
      |> Vehicles.simulated(Enum.map(boats, &elem(&1, 0)))
      |> Vehicles.heard(for {:broken, _, entry, at, heard} <- ticked, do: {entry, at, heard})
      |> Vehicles.break(for {:broken, id, entry, _, _} <- ticked, do: {id, entry})
      |> Vehicles.route(
        for {:moved, id, _, position, body, _} <- ticked, do: {id, was[id], position, body}
      )

    met = List.to_tuple(near)

    Enum.reduce(ticked, {state, []}, fn
      {:moved, id, entry, position, body, outcome}, {acc, boarding} when outcome != nil ->
        acc =
          acc
          |> Vehicles.effects(entry, position, outcome, met)
          |> column(entry, position, outcome.column)
          |> pads(outcome.pads)
          |> paddle(entry, position, body)

        # Too long under water.
        acc = if outcome.ejects, do: Vehicles.eject(acc, entry, position), else: acc
        {acc, boarding ++ for(i <- outcome.boarded, do: {elem(elem(met, i).ref, 1), id})}

      _, acc ->
        acc
    end)
  end

  @doc "The boxes of the boats around the section, which its mobs cannot walk through."
  def solids(state) do
    for {_, store} <- near_fleet(state),
        {id, box} <- store.spatial.solids,
        match?(%{body: %Body{}}, store.entries[id]),
        do: box
  end

  # What its lead did to it (VMC-097b).
  defp led({{:moved, id, entry, position, body, out}, {:ok, boat, _}}, state, leads) do
    {state, body} =
      BoatLeads.after_tick(state, entry, body, leads[id], Map.put(boat, :snapped, out.snapped))

    {{:moved, id, entry, position, body, out}, state}
  end

  defp led({other, _}, state, _leads), do: {other, state}

  defp input(body, at, lead) do
    player = Riding.driver(body.passengers) != nil
    riders = length(body.passengers)

    if Body.carried?(body) do
      # Nobody steers it, and one with a player in front takes no mob in.
      boat = Boat.input(body, at, riders, false, [], nil)
      if player, do: %{boat | seats: 0}, else: boat
    else
      moves = if body.ride, do: body.ride.moves, else: []
      Boat.input(body, at, riders, player, moves, lead)
    end
  end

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
        pitch = 0.8 + 0.4 * :rand.uniform()
        Vehicles.sound(acc, entry, {x + dx, y, z + dz}, name, 1.0, pitch)
    end
  end

  # A boat the kernel cannot step (a chunk it cannot read) stays where it is.
  defp result({id, %{body: body} = entry}, {:ok, boat, outcome}, view, melts) do
    {_, y, _} = at = boat.position
    top = y + EntityTypes.fetch(body.type).height
    rain = fn -> RainQuery.sample(at, top, view) == {:ok, true} end

    case Boat.tick(body, boat, outcome, rain, melts) do
      {:ok, body, heard} ->
        {:moved, id, entry, held(entry, at), body, Map.put(outcome, :heard, heard)}

      {:broken, heard} ->
        {:broken, id, entry, at, heard}
    end
  end

  defp result({id, %{entity: e, body: body} = entry}, _fault, _view, _melts) do
    ride = %{first: {e.x * 1.0, e.y * 1.0, e.z * 1.0}, moves: [], eye_water: false}
    body = %{body | data: Vehicle.wear(body.data), ride: ride}
    {:moved, id, entry, {e.x, e.y, e.z}, body, nil}
  end

  # One in a minecart stays there until that has moved (`CarriedBoats.settle/2`).
  defp held(%{entity: e, body: body}, at),
    do: if(Body.carried?(body), do: {e.x * 1.0, e.y * 1.0, e.z * 1.0}, else: at)

  # A mob a boat may pick up (`AbstractBoat.tick`), all boats being as wide.
  @wide EntityTypes.fetch("minecraft:oak_boat").width

  defp boards?(%{alive: true, type: type, dimensions: {width, _, _}} = body),
    do:
      width < @wide and elem(Body.riding(body), 1) == nil and
        not EntityTypes.tag?(type, "cannot_be_pushed_onto_boats")

  defp boards?(_body), do: false

  defp column(state, _entry, _position, nil), do: state

  defp column(state, entry, position, drags),
    do: Vehicles.event(state, entry, position, if(drags, do: 71, else: 72))

  defp pads(state, pads) do
    breaks =
      for pad <- pads,
          block = read_block(state, pad),
          block != nil,
          do: {:edit, pad, block, nil, nil, [:drops]}

    if breaks == [], do: state, else: elem(Rules.rule_run(state, %{actions: breaks}), 0)
  end
end
