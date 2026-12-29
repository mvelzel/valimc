defmodule Valimc.Entity.Boat do
  @moduledoc """
  Boats, rafts and their chest forms (`AbstractBoat`, VMC-046a1): one entity
  type for every wood, placed by and dropped as the item of the same name.
  A body's data holds what the physics kernel (`Valimc.Physics.Kernel.boats/5`)
  keeps from tick to tick, the vehicle's damage and fire
  (`Valimc.Entity.Vehicle`), its paddles, and for a chest form its 27 slots
  and the loot table that fills them.
  """
  alias Valimc.Data.{EntityTypes, Float32}
  alias Valimc.Entity.{Tags, Vehicle}
  alias Valimc.Protocol.ItemTypes

  @types for name <- EntityTypes.names(),
             String.ends_with?(name, "_boat") or String.ends_with?(name, "_raft"),
             into: MapSet.new(),
             do: name
  @chests for name <- @types, String.contains?(name, "_chest_"), into: MapSet.new(), do: name
  @by_item Map.new(@types, &{ItemTypes.id(&1), &1})
  @slots 27

  @kept [
    :status,
    :sunk,
    :spin,
    :land_friction,
    :last_yd,
    :bubble_time,
    :above_bubbles,
    :bubbles_drag,
    :stuck,
    :fall,
    :wet
  ]

  @doc "Every boat and raft type."
  def types, do: @types
  def boat?(type), do: MapSet.member?(@types, type)
  def chest?(type), do: MapSet.member?(@chests, type)

  @doc "The boat type item `id` places, or nil."
  def of_item(id), do: Map.get(@by_item, id)

  @doc """
  A fresh boat's data. `wet` starts true, so one placed in water makes no
  splash on its first tick (`Entity.firstTick`).
  """
  def data(type) do
    common =
      Map.merge(Vehicle.data(), %{
        status: nil,
        sunk: 0,
        spin: 0.0,
        land_friction: 0.0,
        last_yd: 0.0,
        bubble_time: 0,
        above_bubbles: false,
        bubbles_drag: false,
        stuck: {0.0, 0.0, 0.0},
        fall: 0.0,
        wet: true,
        # `{left, right}`: whether each paddle moves, and how far it turned.
        paddles: {false, false},
        strokes: {0.0, 0.0},
        # What holds it on a lead (`lead/1`, VMC-097b).
        leash: nil
      })

    if chest?(type),
      do: Map.merge(common, %{items: %{}, loot_table: nil, loot_seed: 0}),
      else: common
  end

  @doc """
  A lead to `holder` (`Valimc.Entity.Leashes`), as saved: it looks for its
  holder. `id` is the holder's network id once found, `momentum` the turn the
  lead gives the boat, `at` the section the holder was last seen in and
  `waited` how many ticks it has looked.
  """
  def lead(holder),
    do: %{holder: holder, id: nil, momentum: 0.0, restored: true, at: nil, waited: 0}

  @doc "The network id of what observers see `body` on a lead of, or nil."
  def held_by(%{data: %{leash: %{restored: false, id: id}}}), do: id
  def held_by(_body), do: nil

  @doc "Its entity data beyond `Entity`'s."
  def values(%{data: data}) do
    {left, right} = data.paddles

    Vehicle.values(data) ++
      [
        {:boat_paddle_left, left, false},
        {:boat_paddle_right, right, false},
        {:boat_bubble_time, data.bubble_time, 0}
      ]
  end

  @doc "How many ride it at most (`getMaxPassengers`)."
  def seats(type), do: if(chest?(type), do: 1, else: 2)

  @doc """
  The kernel's boat for `body` at `position`: `riders` how many ride it,
  `driven` whether one of them, a player, moves it, and `moves` the paths
  that player moved it along since the last tick. `lead` is what pulls it
  (`Valimc.World.Section.BoatLeads`).
  """
  def input(
        %{type: type, data: data} = body,
        {x, y, z},
        riders \\ 0,
        driven \\ false,
        moves \\ [],
        lead \\ nil
      ) do
    data
    |> Map.take(@kept)
    |> Map.merge(%{
      position: {x * 1.0, y * 1.0, z * 1.0},
      velocity: body.velocity,
      yaw: body.yaw,
      on_ground: body.on_ground,
      no_gravity: body.no_gravity,
      size: size(type),
      occupied: riders > 0,
      driven: driven,
      moves: moves,
      seats: max(seats(type) - riders, 0),
      lead: lead
    })
  end

  defp size(type) do
    facts = EntityTypes.fetch(type)
    {Float32.round(facts.width), Float32.round(facts.height), Float32.round(facts.eye_height)}
  end

  @doc """
  The body after a tick, from the kernel's `boat` and `outcome`:
  `{:ok, body, met}`, or `{:broken, met}` once fire, lava or a cactus
  broke it (`Vehicle.burn/6`). `rain` tells whether it stands in rain.
  """
  def tick(%{data: data} = body, boat, outcome, rain, melts \\ true) do
    data = data |> Vehicle.wear() |> Map.merge(Map.take(boat, @kept))
    spared = Tags.invulnerable?(body.preserved)

    case Vehicle.burn(data, outcome.lava, outcome.touched, rain, spared, melts) do
      {_, true, met} ->
        {:broken, met}

      {data, false, met} ->
        # What a player's moves start from until the next tick, and its
        # paddles, still once no player holds them.
        ride = %{first: boat.position, moves: [], eye_water: outcome.eye_water}

        paddles =
          if match?([{_, _, :player} | _], body.passengers),
            do: data.paddles,
            else: {false, false}

        data = %{data | paddles: paddles, strokes: turned(data.strokes, paddles)}

        {:ok,
         %{
           body
           | velocity: boat.velocity,
             yaw: boat.yaw,
             on_ground: boat.on_ground,
             data: data,
             ride: ride
         }, met}
    end
  end

  @stroke Float32.round(:math.pi() / 8)
  @half Float32.round(:math.pi() / 4)
  @turn Float32.round(:math.pi() * 2)

  defp turned({left, right}, {left_moves, right_moves}),
    do: {turned(left, left_moves), turned(right, right_moves)}

  defp turned(position, true), do: Float32.round(position + @stroke)
  defp turned(_position, false), do: 0.0

  @doc """
  The sides (0 left, 1 right) whose moving `paddles` strike now, from the
  `strokes` they stood at.
  """
  def strokes({left, right}, {left_moves, right_moves}) do
    for {side, position, true} <- [{0, left, left_moves}, {1, right, right_moves}],
        :math.fmod(position, @turn) <= @half,
        :math.fmod(Float32.round(position + @stroke), @turn) >= @half,
        do: side
  end

  @doc "How many slots a chest form has."
  def slots, do: @slots
end
