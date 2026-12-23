defmodule Valimc.Entity.Vehicle do
  @moduledoc """
  What every boat and minecart shares (`VehicleEntity`, VMC-046a1), over the
  fields a body's data keeps for it: `hurt` (ticks it still rocks),
  `hurt_dir` (which way), `damage`, which wears off by one a tick and breaks
  the vehicle above 40, `fire_ticks` and `on_fire`.
  """
  alias Valimc.Data.Float32
  alias Valimc.Entity.ItemBurning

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
  def hurt(data, amount) do
    damage = Float32.round(data.damage + Float32.round(amount * 10.0))
    {%{data | hurt: 10, hurt_dir: -data.hurt_dir, damage: damage}, damage > 40.0}
  end

  @doc "One tick of its rocking and damage."
  def wear(data) do
    damage = if data.damage > 0.0, do: Float32.round(data.damage - 1.0), else: data.damage
    %{data | hurt: max(data.hurt - 1, 0), damage: damage}
  end

  @doc """
  One tick's fire, lava and cactus (`ItemBurning.burn/6`): `{data, broken}`
  with `lava` whether it began the tick in lava, `passes` the contacts of
  each pass over the blocks it met, and `rain` whether it stands in rain.
  """
  def burn(data, lava, passes, rain) do
    {data, broken, on_fire} = ItemBurning.burn(data, false, lava, passes, rain, &hurt/2)
    {%{data | on_fire: on_fire}, broken}
  end
end
