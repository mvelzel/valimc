defmodule Valimc.World.Smash do
  @moduledoc """
  A mace's smash knockback (VMC-037q, `MaceItem.knockback`): after a smash
  hurts its target, every living body but the attacker and the target whose
  box meets the target's grown by 3.5 and that stands within 3.5 of the
  target is pushed away from it, harder the nearer it is:
  `(3.5 - distance) × 0.7 × (2 after a fall of more than 5 blocks) × (1 -
  knockback resistance)` along the direction from the target, and 0.7 up.

  The target's owner pushes its own bodies (`hits/2`, applied like an
  explosion's push) and hands the smash to the group's players, whose
  sessions push themselves (`Valimc.Player.Explosions.smash/2`). The
  attacker's teammates are left out; no body here is tamed or a marker armour
  stand, which vanilla leaves out too.
  """
  alias Valimc.Data.{Float32, Grid}
  alias Valimc.Entity.{Body, NativeBody}
  alias Valimc.World.Explosion
  alias Valimc.World.Scoreboard.Allies

  @enforce_keys [:center, :box, :attacker, :target]
  defstruct [:center, :box, :attacker, :target, heavy: false]

  @radius 3.5
  # `0.7F` as Java widens it.
  @power Float32.round(0.7)

  @doc "The box bodies must meet: the target's grown by 3.5 (`inflate`)."
  def reach(%__MODULE__{box: {x0, y0, z0, x1, y1, z1}}),
    do: {x0 - @radius, y0 - @radius, z0 - @radius, x1 + @radius, y1 + @radius, z1 + @radius}

  @doc "The section keys (`{sx, sz}`) whose bodies the reach may hold."
  def sections(%__MODULE__{} = smash) do
    {x0, _, z0, x1, _, z1} = reach(smash)
    chunk = fn v -> Integer.floor_div(floor(v), 16) end

    for cx <- chunk.(x0)..chunk.(x1),
        cz <- chunk.(z0)..chunk.(z1),
        uniq: true,
        do: Grid.region_key({cx, cz})
  end

  @doc """
  The push on a body at `position` with knockback resistance `resistance`
  (`getKnockbackPower` and `push`), or nil when it is out of range or gets
  none.
  """
  def impulse(%__MODULE__{center: {cx, cy, cz}} = smash, {x, y, z}, resistance) do
    {dx, dy, dz} = {x - cx, y - cy, z - cz}
    squared = dx * dx + dy * dy + dz * dz
    length = :math.sqrt(squared)
    power = (@radius - length) * @power * if(smash.heavy, do: 2, else: 1) * (1.0 - resistance)

    cond do
      squared > @radius * @radius or power <= 0.0 -> nil
      # `Vec3.normalize` leaves a vector shorter than 1.0E-5 at zero.
      length < 1.0e-5 -> {0.0, @power, 0.0}
      true -> {dx / length * power, @power, dz / length * power}
    end
  end

  @doc """
  What the smash does to entries of an owner's store (`id => entry`):
  `[{id, {:push, impulse}}]` for its living bodies.
  """
  def hits(%__MODULE__{} = smash, entries) do
    reach = reach(smash)

    for {id, %{kind: :mob, entity: %{x: x, y: y, z: z, uuid: uuid}} = entry} <- entries,
        uuid not in [smash.attacker, smash.target],
        not Allies.allied?(smash.attacker, uuid, entry.body),
        living?(entry),
        Explosion.box_hit?(entry, reach),
        impulse = impulse(smash, {x, y, z}, resistance(entry)),
        impulse != nil,
        do: {id, {:push, impulse}}
  end

  defp living?(%{body: %NativeBody{alive: alive}}), do: alive
  defp living?(%{body: %Body{mob: %{}} = body}), do: Body.alive?(body)
  defp living?(_entry), do: false

  defp resistance(%{body: %NativeBody{knockback_resistance: resistance}}), do: resistance || 0.0

  defp resistance(%{body: %Body{type: type, mob: %{attributes: attributes}}}),
    do: Valimc.Entity.Mob.base(type, attributes, "minecraft:knockback_resistance")

  defp resistance(_entry), do: 0.0
end
