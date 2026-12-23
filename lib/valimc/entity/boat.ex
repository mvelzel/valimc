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
  alias Valimc.Entity.Vehicle
  alias Valimc.Protocol.{ItemStack, ItemTypes}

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
        wet: true,
        # `{left, right}`: whether each paddle moves, and how far it turned.
        paddles: {false, false},
        strokes: {0.0, 0.0}
      })

    if chest?(type),
      do: Map.merge(common, %{items: %{}, loot_table: nil, loot_seed: 0}),
      else: common
  end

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
  that player moved it along since the last tick.
  """
  def input(
        %{type: type, data: data} = body,
        {x, y, z},
        riders \\ 0,
        driven \\ false,
        moves \\ []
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
      seats: max(seats(type) - riders, 0)
    })
  end

  defp size(type) do
    facts = EntityTypes.fetch(type)
    {Float32.round(facts.width), Float32.round(facts.height), Float32.round(facts.eye_height)}
  end

  @doc """
  The body after a tick, from the kernel's `boat` and `outcome`:
  `{:ok, body}`, or `:broken` once fire, lava or a cactus broke it. `rain`
  tells whether it stands in rain.
  """
  def tick(%{data: data} = body, boat, outcome, rain) do
    data = data |> Vehicle.wear() |> Map.merge(Map.take(boat, @kept))

    case Vehicle.burn(data, outcome.lava, outcome.touched, rain) do
      {_, true} ->
        :broken

      {data, false} ->
        {:ok, %{body | velocity: boat.velocity, on_ground: boat.on_ground, data: data}}
    end
  end

  @doc """
  What breaking it leaves (`VehicleEntity.destroy`): its item with its name
  (`{:item, stack}`, none for a creative player's hit) and, scattered, what
  its chest holds.
  """
  def drops(%{type: type, data: data, custom_name: name}, item \\ true) do
    held = for {_, stack} <- Enum.sort(Map.get(data, :items, %{})), do: {:scatter, stack}

    if item do
      stack = ItemStack.new(type)
      named = %{stack | components: %{"minecraft:custom_name" => name}}
      stack = if name, do: named, else: stack
      [{:item, stack} | held]
    else
      held
    end
  end

  @doc "How many slots a chest form has."
  def slots, do: @slots
end
