defmodule Valimc.Entity.Vehicle do
  @moduledoc """
  What every boat and minecart shares (`VehicleEntity`, VMC-046a1), over the
  fields a body's data keeps for it: `hurt` (ticks it still rocks),
  `hurt_dir` (which way), `damage`, which wears off by one a tick and breaks
  the vehicle above 40, `fire_ticks` and `on_fire`. What differs by type
  (seats, slots, item, the way its riders get off) is asked here too and
  answered by `Valimc.Entity.Boat` and `Valimc.Entity.Cart` (VMC-046b2).
  """
  alias Valimc.Data.Float32
  alias Valimc.Entity.{Boat, Cart, ItemBurning, Projectile}
  alias Valimc.Protocol.ItemStack

  @cushion "minecraft:cushion"

  @doc "Whether `type` is a boat, raft or modelled minecart."
  def vehicle?(type), do: Boat.boat?(type) or Cart.cart?(type)

  @doc "How many ride it at most; a cushion takes one, though it is no vehicle of these."
  def seats(@cushion), do: 1
  def seats(type), do: if(Cart.cart?(type), do: Cart.seats(type), else: Boat.seats(type))

  @doc "How many slots it carries, 0 for none."
  def slots(type) do
    cond do
      Cart.cart?(type) -> Cart.slots(type)
      Boat.chest?(type) -> Boat.slots()
      true -> 0
    end
  end

  @doc "How a rider gets off vehicle `body` (`Physics.Kernel.get_off/6`'s way)."
  def way(%{type: @cushion}), do: :top

  def way(%{type: type, data: data, yaw: yaw}),
    do: if(Cart.cart?(type), do: Cart.forward(yaw, data.flipped), else: :boat)

  @doc """
  What breaking it leaves (`VehicleEntity.destroy`): its item with its name
  (`{:item, stack}`, none for a creative player's hit) and, scattered, what
  its chest holds, or the loot table (`{:loot, data}`) that has yet to fill it.
  """
  def drops(%{type: type, data: data, custom_name: name}, item \\ true) do
    # `AbstractBoat.remove`: its lead (VMC-097b).
    lead =
      if match?(%{leash: %{restored: false}}, data),
        do: [{:drop, ItemStack.new("minecraft:lead")}],
        else: []

    held =
      case data do
        %{loot_table: table} when table != nil -> [{:loot, Map.put(data, :slots, slots(type))}]
        _ -> for {_, stack} <- Enum.sort(Map.get(data, :items, %{})), do: {:scatter, stack}
      end

    if item do
      stack = ItemStack.new(if(Cart.cart?(type), do: Cart.drop(type), else: type))
      named = %{stack | components: %{"minecraft:custom_name" => name}}
      stack = if name, do: named, else: stack
      [{:item, stack} | lead ++ held]
    else
      lead ++ held
    end
  end

  @doc "The fence knot a boat's lead lets go as it breaks: `%{knot: cell}` or none."
  def tied(%{data: %{leash: %{holder: {:knot, cell}}}}), do: %{knot: cell}
  def tied(_body), do: %{}

  @doc "The shared fields of a fresh vehicle's data."
  def data, do: %{hurt: 0, hurt_dir: 1, damage: 0.0, fire_ticks: 0, on_fire: false}

  @doc "Its shared entity data (`VehicleEntity.defineSynchedData`)."
  def values(data),
    do: [
      {:vehicle_hurt, data.hurt, 0},
      {:vehicle_hurt_dir, data.hurt_dir, 1},
      {:vehicle_damage, data.damage, 0.0}
    ]

  @doc """
  `VehicleEntity.hurtServer`: `{data, broken}` after a hit of `amount`, which
  counts ten times.
  """
  def hurt(data, amount, _source \\ nil) do
    damage = Float32.round(data.damage + Float32.round(amount * 10.0))
    {%{data | hurt: 10, hurt_dir: -data.hurt_dir, damage: damage}, damage > 40.0}
  end

  @doc """
  The hit of a damage source on vehicle `body`: `{data, gone}`. `ignites`
  whether it is fire or an explosion, `creative` whether a creative player
  dealt it, `by` who did (a hit's attacker), `arrow` a burning arrow's motion.
  """
  def struck(%{data: data, velocity: {vx, _, vz}}, amount, source) do
    ignites = Map.get(source, :ignites, false)
    creative = Map.get(source, :creative, false)
    {struck, gone} = Cart.struck(data, amount, ignites, creative, vx * vx + vz * vz)

    case {struck, source} do
      # Set off by its shot, whoever lit it before (`MinecartTNT.hurtServer`).
      {%{fuse: _}, %{arrow: {x, y, z}}} ->
        {%{struck | blast: x * x + y * y + z * z, lit_by: Projectile.lighter(source[:by])}, gone}

      {%{lit: true, lit_by: nil}, _} when data.fuse < 0 ->
        {%{struck | lit_by: Projectile.lighter(source[:by])}, gone}

      _ ->
        {struck, gone}
    end
  end

  @doc "One tick of its rocking and damage."
  def wear(data) do
    damage = if data.damage > 0.0, do: Float32.round(data.damage - 1.0), else: data.damage
    %{data | hurt: max(data.hurt - 1, 0), damage: damage}
  end

  @doc """
  One tick's fire, lava and cactus (`ItemBurning.burn/7`): `{data, broken,
  met}`, the sounds and the cells of powder snow that put it out, with `lava` whether it began the tick in lava, `passes` the contacts of
  each pass over the blocks it met, and `rain` whether it stands in rain.
  None is narrow enough to get into a cauldron. `spared` is one it does not hurt,
  `melts` whether powder snow melts of it (the `mob_griefing` rule).
  """
  def burn(data, lava, passes, rain, spared, melts) do
    hurt = if spared, do: nil, else: &hurt/3

    {data, broken, on_fire, doused, sounds} =
      ItemBurning.burn(data, false, lava, passes, rain, hurt, melts)

    {%{data | on_fire: on_fire}, broken, doused ++ sounds}
  end
end
