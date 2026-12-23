defmodule Valimc.Entity.FireworkRocket do
  @moduledoc """
  Firework rockets (VMC-044e6, vanilla's `FireworkRocketEntity`), a
  projectile body (`Valimc.Entity.Projectile`) whose data holds its item,
  its life and lifetime, whether it was shot at an angle (no boost) and its
  last move's horizontal collision (`in_ground`, which its next boost
  reads). The kernel moves it (`{:rocket, angle}`); `World.Projectiles`
  plans its launch sound, its explosion on what it hits (a block only with
  bursts) or past its lifetime, event 17 and the explosion's damage
  (`hurts/4`).

  One attached to a gliding player (`attached/2`, VMC-046e) stays at the
  player's hand and pushes it (`Valimc.Player.Gliding`); its explosion
  spares the player nothing.

  A celebrating villager's rocket is `celebration/2`'s item (one burst of a
  dye's firework colour) from its eyes (`new/3`).
  """
  alias Valimc.Data.Float32
  alias Valimc.Entity.Projectile
  alias Valimc.Physics.Clip
  alias Valimc.Protocol.ItemStack

  @type_name "minecraft:firework_rocket"
  # `DyeColor.getFireworkColor` in `DyeColor` order (white to black).
  @colors {15_790_320, 15_435_844, 12_801_229, 6_719_955, 14_602_026, 4_312_372, 14_188_952,
           4_408_131, 11_250_603, 2_651_799, 8_073_150, 2_437_522, 5_320_730, 3_887_386,
           11_743_532, 1_973_019}
  # Its box (`EntityType.FIREWORK_ROCKET`: 0.25 by 0.25).
  @half 0.125
  @height 0.25

  @doc "The entity type."
  def type, do: @type_name

  @doc "`DyeColor.getFireworkColor` of each dye, in `DyeColor` order."
  def colours, do: Tuple.to_list(@colors)

  @doc "Its data's defaults (`Projectile.data/1`)."
  def data,
    do: %{
      item: ItemStack.new("firework_rocket"),
      life: 0,
      lifetime: 0,
      angle: false,
      # The player it is attached to, `%{uuid, id}`, or nil.
      attached: nil,
      in_ground: false
    }

  @doc """
  `CelebrateVillagersSurvivedRaid.getFirework(color, flight)`: a rocket of
  `flight` with one burst of dye `dye`'s (0..15) firework colour.
  """
  def celebration(dye, flight) when dye in 0..15 and flight in 0..2 do
    stack = ItemStack.new("firework_rocket")

    burst = %{
      "shape" => "burst",
      "colors" => [elem(@colors, dye)],
      "fade_colors" => [],
      "has_trail" => false,
      "has_twinkle" => false
    }

    fireworks = %{"flight_duration" => flight, "explosions" => [burst]}
    %{stack | components: Map.put(stack.components, "minecraft:fireworks", fireworks)}
  end

  @doc "The rocket item's flight duration (0 without fireworks)."
  def flight(%ItemStack{} = stack), do: Map.get(fireworks(stack), "flight_duration", 0)

  @doc "The rocket item's explosions."
  def explosions(%ItemStack{} = stack), do: Map.get(fireworks(stack), "explosions", [])

  defp fireworks(stack) do
    case ItemStack.component(stack, "minecraft:fireworks") do
      %{} = f -> f
      _ -> %{}
    end
  end

  @doc """
  `FireworkRocketEntity(level, owner, x, y, z, stack)` (shot at angle
  `angle`): its motion `(triangle(0, 0.002297), 0.05, triangle(0,
  0.002297))` and lifetime `10 · (1 + flight) + nextInt(6) + nextInt(7)`
  from its own random.
  """
  def new(owner, %ItemStack{} = stack, angle \\ false) do
    body = Projectile.new(@type_name, owner, stack)
    velocity = {triangle(0.002297), 0.05, triangle(0.002297)}
    lifetime = 10 * (1 + flight(stack)) + :rand.uniform(6) - 1 + :rand.uniform(7) - 1
    %{body | velocity: velocity, data: %{body.data | lifetime: lifetime, angle: angle}}
  end

  @doc "A rocket attached to the player that is its `owner`."
  def attached(%{uuid: uuid, id: id} = owner, %ItemStack{} = stack) do
    body = new(owner, stack)
    %{body | data: %{body.data | attached: %{uuid: uuid, id: id}}}
  end

  @doc "The damage of `explosions` bursts where they go off."
  def damage(0), do: 0.0
  def damage(explosions), do: Float32.round(5.0 + explosions * 2)

  defp triangle(deviation), do: deviation * (:rand.uniform_real() - :rand.uniform_real())

  @doc """
  `dealExplosionDamage` of a rocket at `{x, y, z}` with `explosions`
  bursts: `5 + 2 · explosions` (none without bursts), scaled by
  `sqrt((5 − distance) / 5)`, to each living target (`%{position, box}`)
  whose box meets the rocket's inflated by 5, within 5 blocks and seen from
  the rocket at its feet or half its height (`read` gives a cell's block):
  `[{target, damage}]`.
  """
  def hurts(_position, 0, _targets, _read), do: []

  def hurts({x, y, z} = at, explosions, targets, read) do
    amount = damage(explosions)

    area =
      {x - @half - 5.0, y - 5.0, z - @half - 5.0, x + @half + 5.0, y + @height + 5.0,
       z + @half + 5.0}

    for %{position: {tx, ty, tz}, box: box} = target <- targets,
        meets?(box, area),
        dx = x - tx,
        dy = y - ty,
        dz = z - tz,
        dx * dx + dy * dy + dz * dz <= 25.0,
        sees?(at, target, read) do
      {fx, fy, fz} = {Float32.round(dx), Float32.round(dy), Float32.round(dz)}
      # `Entity.distanceTo`, a float after every step.
      across = Float32.round(Float32.round(fx * fx) + Float32.round(fy * fy))
      distance = Float32.round(:math.sqrt(Float32.round(across + Float32.round(fz * fz))))
      {target, Float32.round(amount * Float32.round(:math.sqrt((5.0 - distance) / 5.0)))}
    end
  end

  defp meets?({a0, a1, a2, a3, a4, a5}, {b0, b1, b2, b3, b4, b5}),
    do: a0 < b3 and a3 > b0 and a1 < b4 and a4 > b1 and a2 < b5 and a5 > b2

  # Two collider rays, to the target's feet and to half its height.
  defp sees?(at, %{position: {tx, ty, tz}, box: {_, y0, _, _, y1, _}}, read) do
    Enum.any?([ty, ty + (y1 - y0) * 0.5], fn y ->
      Clip.clip(at, {tx, y, tz}, :none, read, :collider).miss
    end)
  end
end
