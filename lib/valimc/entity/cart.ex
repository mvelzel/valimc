defmodule Valimc.Entity.Cart do
  @moduledoc """
  Minecarts (`AbstractMinecart`, VMC-046b2): the one a mob or player rides,
  the chest minecart with its 27 slots and loot table, and the furnace
  minecart with its fuel. A body's data holds what the physics kernel
  (`Valimc.Physics.Kernel.carts/6`) keeps from tick to tick, the vehicle's
  damage and fire (`Valimc.Entity.Vehicle`), and the block it shows, when
  that is not its type's own (`display`, `offset`).

  A minecart never runs vanilla's `baseTick`: its fire does not burn down nor
  hurt it, only what it touches and lava do.
  """
  alias Valimc.Data.{EntityTypes, Float32}
  alias Valimc.Entity.{ItemBurning, Vehicle}
  alias Valimc.Living.Burning
  alias Valimc.Protocol.{ItemTypes, Registries}
  alias Valimc.Text.{Reader, Snbt}

  # The height of the block in it (`getDefaultDisplayOffset`), its slots and
  # how it moves; checked against vanilla's by `check_minecarts.exs`.
  @types %{
    "minecraft:minecart" => %{offset: 6, slots: 0, kind: :rideable},
    "minecraft:chest_minecart" => %{offset: 8, slots: 27, kind: :container},
    "minecraft:furnace_minecart" => %{offset: 6, slots: 0, kind: :furnace}
  }
  @by_item Map.new(Map.keys(@types), &{ItemTypes.id(&1), &1})
  @fuels Registries.tag("minecraft:item", "minecraft:furnace_minecart_fuel")

  # `MinecartFurnace`: what one item burns, and the most it holds.
  @fuel 3600
  @full 32_000

  @kept [:flipped, :stuck, :fall, :wet, :first]

  @doc "Every minecart type that is modelled, with its facts."
  def types, do: @types
  def cart?(type), do: is_map_key(@types, type)

  @doc "The minecart type item `id` places, or nil."
  def of_item(id), do: Map.get(@by_item, id)
  def slots(type), do: Map.fetch!(@types, type).slots

  @doc "How many ride it at most: only the plain one takes anybody (`isRideable`)."
  def seats(type), do: if(Map.fetch!(@types, type).kind == :rideable, do: 1, else: 0)

  @doc "A fresh minecart's data."
  def data(type) do
    common =
      Map.merge(Vehicle.data(), %{
        flipped: false,
        stuck: {0.0, 0.0, 0.0},
        fall: 0.0,
        wet: false,
        # `Entity.firstTick`: water it is made in makes no splash.
        first: true,
        display: nil,
        offset: nil
      })

    case Map.fetch!(@types, type).kind do
      :container -> Map.merge(common, %{items: %{}, loot_table: nil, loot_seed: 0})
      :furnace -> Map.merge(common, %{fuel: 0, push_x: 0.0, push_y: 0.0, push_z: 0.0})
      _ -> common
    end
  end

  @doc "Its entity data beyond `Entity`'s."
  def values(%{type: type, data: data}) do
    offset = Map.fetch!(@types, type).offset

    Vehicle.values(data) ++
      [{:cart_display, data.display, nil}, {:cart_offset, data.offset || offset, offset}] ++
      case data do
        %{fuel: fuel} -> [{:furnace_cart_fuel, fuel > 0, false}]
        _ -> []
      end
  end

  @doc """
  The kernel's minecart for `body` at `position`: `signal` what a comparator
  reads of its container, nil while its loot is not rolled; `intent` where
  the player riding it wants to go, or nil.
  """
  def input(%{type: type, data: data} = body, {x, y, z}, signal, intent) do
    facts = EntityTypes.fetch(type)

    data
    |> Map.take(@kept)
    |> Map.merge(%{
      position: {x * 1.0, y * 1.0, z * 1.0},
      velocity: body.velocity,
      yaw: body.yaw,
      on_ground: body.on_ground,
      no_gravity: body.no_gravity,
      size:
        {Float32.round(facts.width), Float32.round(facts.height), Float32.round(facts.eye_height)},
      kind: Map.fetch!(@types, type).kind,
      signal: signal,
      push: with(%{push_x: x, push_y: y, push_z: z} <- data, do: {x, y, z}, else: (_ -> nil)),
      occupied: body.passengers != [],
      intent: intent
    })
  end

  @doc """
  The body after a tick, from the kernel's `cart` and `outcome`: `{:ok,
  body}`, or `:broken` once fire, lava or a cactus broke it. `rain` tells
  whether it stands in rain.
  """
  def tick(%{data: data} = body, cart, outcome, rain) do
    data = data |> Vehicle.wear() |> Map.merge(Map.take(cart, @kept))
    activated = outcome.activated == true and Map.fetch!(@types, body.type).kind == :rideable
    # An activator rail works between its moves and what it ends in.
    {moves, ends} = Enum.split(outcome.touched, -1)

    with {data, false} <- ItemBurning.contacts(data, moves, rain, &Vehicle.hurt/2),
         data = if(activated, do: shaken(data), else: data),
         {data, false} <- ItemBurning.contacts(data, ends, rain, &Vehicle.hurt/2),
         {data, false} <- lava(data, outcome.lava) do
      data = if Map.has_key?(data, :fuel), do: burned(data, cart.push), else: data

      {:ok,
       %{
         body
         | velocity: cart.velocity,
           yaw: cart.yaw,
           pitch: 0.0,
           on_ground: cart.on_ground,
           data: data
       }}
    else
      {_, true} -> :broken
    end
  end

  # `Minecart.activateMinecart` with power.
  defp shaken(%{hurt: 0} = data),
    do: %{data | hurt: 10, hurt_dir: -data.hurt_dir, damage: 50.0}

  defp shaken(data), do: data

  defp lava(data, false), do: {data, false}

  defp lava(data, true) do
    {:ok, ignition} = Burning.lava(data.fire_ticks, false, 1.0)
    Vehicle.hurt(%{data | fire_ticks: ignition.ticks}, 4.0)
  end

  # `MinecartFurnace.tick`.
  defp burned(%{fuel: fuel} = data, push) do
    fuel = max(fuel - 1, 0)
    # Its height, from a slope, is kept but never saved.
    {x, y, z} = if fuel == 0, do: {0.0, 0.0, 0.0}, else: push
    %{data | fuel: fuel, push_x: x, push_y: y, push_z: z}
  end

  @doc """
  `MinecartFurnace.addFuel`: the data after `stack` was put in by someone at
  `from`, whom it leaves behind, or `:refused`.
  """
  def fuel(%{data: %{fuel: fuel} = data}, {x, _, z}, stack, {px, _, pz}) do
    if stack != nil and stack.item_id in @fuels and fuel + @fuel <= @full,
      do: {:ok, %{data | fuel: fuel + @fuel, push_x: x - px, push_y: 0.0, push_z: z - pz}},
      else: :refused
  end

  def fuel(_body, _at, _stack, _from), do: :refused

  @doc "The way a minecart faces as its riders get off (`getMotionDirection`), `{x, z}`."
  def forward(yaw, flipped) do
    quarter = Integer.mod(floor(yaw / 90.0 + 0.5) + if(flipped, do: 3, else: 1), 4)
    # South, west, north, east (`Direction.from2DDataValue`).
    elem({{0, 1}, {-1, 0}, {0, -1}, {1, 0}}, quarter)
  end

  @doc """
  What generation gave a minecart (`preserved`, a mineshaft's loot table) in
  its data: `{data, preserved}`, what is not its own left as it was.
  """
  def from_preserved(preserved, %{loot_table: _} = data) when is_binary(preserved) do
    case Snbt.parse_compound(Reader.new(preserved)) do
      {{:compound, %{"LootTable" => {:string, table}} = tags}, _} ->
        seed =
          case tags["LootTableSeed"] do
            {kind, seed} when kind in [:long, :int] -> seed
            _ -> 0
          end

        {%{data | loot_table: table, loot_seed: seed}, nil}

      _ ->
        {data, preserved}
    end
  end

  def from_preserved(preserved, data), do: {data, preserved}
end
