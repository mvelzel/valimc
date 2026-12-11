defmodule Valimc.Living.Spear do
  @moduledoc """
  A spear's rules (VMC-037q), pure and in vanilla's float arithmetic:

  - its reach (`AttackRange`: a player's in survival or creative) and the
    bodies along its look within it (`ProjectileUtil.getHitEntitiesAlong`,
    with the block clip left to the caller);
  - what a stab deals (`Player.stabAttack`): the attack damage scaled by the
    attack strength unless the spear is in use, with the weapon's enchantment
    bonus;
  - the charge (`KineticWeapon.damageEntities`): the speeds along the look,
    which of its dismount, knockback and damage conditions hold, and the
    damage by the relative speed.

  `CombatOracle spears` checks them (stage `spears`).
  """
  alias Valimc.Data.{Box, Float32}

  @doc """
  `{min, max, margin}` of the player's reach with `range` (a weapon's
  `attack_range`, nil for `AttackRange.defaultFor`: the entity interaction
  range `interaction`) in game mode `mode`.
  """
  def reach(nil, _mode, interaction), do: {0.0, Float32.round(interaction), 0.0}

  def reach(range, :creative, _interaction),
    do: {range.min_creative_reach, range.max_creative_reach, range.hitbox_margin}

  def reach(range, _mode, _interaction),
    do: {range.min_reach, range.max_reach, range.hitbox_margin}

  @doc """
  The search's segment (`getHitEntitiesAlong`): from the eye along `look`
  between the reach's ends, the far end further by the player's known
  movement along the look.
  """
  def segment(eye, look, known, {min, max, _margin}) do
    ahead = max(0.0, dot(known, look))
    {add(eye, scale(look, min)), add(eye, scale(look, max + ahead))}
  end

  @doc """
  The ids of `bodies` (`[{id, box}]`) the segment `from`..`to` meets
  (`getManyEntityHitResult`): a box holding `from`, one the segment enters,
  or, with a margin, one the segment's margin-grown box enters whose surface
  `clip` (`fn from, to -> blocking point or nil`) leaves in sight.
  """
  def hits(from, to, margin, bodies, clip \\ fn _from, _to -> nil end) do
    {fx, fy, fz} = from
    half = margin / 2.0

    area =
      {fx - half, fy - half, fz - half, fx + half, fy + half, fz + half}
      |> Box.expand_towards(subtract(to, from))
      |> inflate(1.0)

    for {id, box} <- bodies, Box.intersects?(box, area), hit?(box, from, to, margin, clip), do: id
  end

  defp hit?(box, from, to, margin, clip) do
    cond do
      contains?(box, from) ->
        true

      Box.clip(box, from, to) != nil ->
        true

      margin > 0.0 ->
        case Box.clip(inflate(box, margin), from, to) do
          nil ->
            false

          outside ->
            center = center(box)
            Box.clip(box, outside, clip.(outside, center) || center) != nil
        end

      true ->
        false
    end
  end

  @doc """
  What a stab deals (`Player.stabAttack`): `damage` the base (the attack
  damage attribute, or a charge's), `enchanted` that base after the weapon's
  enchantments against the target, `strength` the attack strength, `using`
  whether the spear is in use (a charge), `dealt` whether it deals damage.
  `{amount, magic}`: the damage and the enchantments' boost.
  """
  def stab(damage, enchanted, strength, using, dealt) do
    magic = Float32.round(enchanted - damage)

    {damage, magic} =
      if using,
        do: {damage, magic},
        else: {Float32.round(damage * scale_factor(strength)), Float32.round(magic * strength)}

    {if(dealt, do: Float32.round(damage + magic), else: 0.0), magic}
  end

  # `baseDamageScaleFactor`: 0.2 + 0.8 × strength².
  defp scale_factor(strength),
    do: Float32.round(0.2 + Float32.round(Float32.round(strength * strength) * 0.8))

  @doc """
  A charge's speeds (`KineticWeapon.damageEntities`): the attacker's speed
  along `look` (its known movement a tick, times 20) and its speed relative
  to a target's (`target` its known movement), never below zero.
  """
  def speeds(look, known, target) do
    attacker = dot(look, scale(known, 20.0))
    {attacker, max(0.0, attacker - dot(look, scale(target, 20.0)))}
  end

  @doc """
  Which of the charge's conditions hold after `used` ticks of use past its
  delay (`Condition.test`, a player's factor 1): `%{dismount, knockback,
  damage}`.
  """
  def conditions(kinetic, used, attacker, relative) do
    test = fn
      nil -> false
      c -> used <= c.ticks and attacker >= c.speed and relative >= c.relative
    end

    %{
      dismount: test.(kinetic.dismount),
      knockback: test.(kinetic.knockback),
      damage: test.(kinetic.damage)
    }
  end

  @doc "A charge's damage: the base attack damage and the relative speed by its multiplier."
  def charge_damage(base, kinetic, relative),
    do: Float32.round(Float32.round(base) + floor(relative * kinetic.multiplier))

  @doc """
  Lunge's impulse (`ApplyEntityImpulse`): `direction` in the look's frame
  (`calculateViewQuaternion` of `pitch` and `yaw`, JOML's float
  quaternion), scaled by `scale` and by `magnitude`.
  """
  def impulse({dx, dy, dz}, {sx, sy, sz}, magnitude, pitch, yaw) do
    {x, y, z} = rotate(quaternion(pitch, yaw), {dx, dy, dz})
    {x * sx * magnitude, y * sy * magnitude, z * sz * magnitude}
  end

  @deg Float32.round(:math.pi() / 180.0)
  @half_pi Float32.round(:math.pi() * 0.5)
  @two_pi Float32.round(:math.pi() * 2.0)
  @pi Float32.round(:math.pi())

  # `new Quaternionf().rotationY(-yaw°).rotateX(pitch°)`.
  defp quaternion(pitch, yaw) do
    a = Float32.round(Float32.round(-Float32.round(yaw)) * @deg)
    b = Float32.round(Float32.round(pitch) * @deg)
    {sa, ca} = half(a)
    {sb, cb} = half(b)
    # (0, sa, 0, ca) turned about x by (sb, cb): `rotateX`.
    {f(f(ca * sb) + f(0.0 * cb)), f(f(sa * cb) + f(0.0 * sb)), f(f(0.0 * cb) - f(sa * sb)),
     f(f(ca * cb) - f(0.0 * sb))}
  end

  # JOML's `sin(angle × 0.5f)` and `cosFromSin`: the cosine from the sine,
  # its sign by the angle's quadrant.
  defp half(angle) do
    h = f(angle * 0.5)
    s = f(:math.sin(h))
    c = f(:math.sqrt(f(1.0 - f(s * s))))
    a = f(h + @half_pi)
    b = f(a - f(trunc(f(a / @two_pi)) * @two_pi))
    b = if b < 0.0, do: f(@two_pi + b), else: b
    {s, if(b >= @pi, do: -c, else: c)}
  end

  # `Quaternionf.transform(x, y, z, Vector3d)`: float coefficients on the
  # double vector.
  defp rotate({qx, qy, qz, qw}, {x, y, z}) do
    {xx, yy, zz, ww} = {f(qx * qx), f(qy * qy), f(qz * qz), f(qw * qw)}
    {xy, xz, yz, xw} = {f(qx * qy), f(qx * qz), f(qy * qz), f(qx * qw)}
    {zw, yw} = {f(qz * qw), f(qy * qw)}
    k = f(1.0 / f(f(f(xx + yy) + zz) + ww))
    two = fn v -> f(f(2.0 * v) * k) end
    diag = fn a, b, c, d -> f(f(f(f(a - b) - c) + d) * k) end

    {diag.(xx, yy, zz, ww) * x + two.(f(xy - zw)) * y + two.(f(xz + yw)) * z,
     two.(f(xy + zw)) * x + diag.(yy, xx, zz, ww) * y + two.(f(yz - xw)) * z,
     two.(f(xz - yw)) * x + two.(f(yz + xw)) * y + diag.(zz, xx, yy, ww) * z}
  end

  defp f(v), do: Float32.round(v)

  defp contains?({x0, y0, z0, x1, y1, z1}, {x, y, z}),
    do: x >= x0 and x < x1 and y >= y0 and y < y1 and z >= z0 and z < z1

  defp center({x0, y0, z0, x1, y1, z1}),
    do: {(x0 + x1) / 2.0, (y0 + y1) / 2.0, (z0 + z1) / 2.0}

  defp inflate({x0, y0, z0, x1, y1, z1}, d),
    do: {x0 - d, y0 - d, z0 - d, x1 + d, y1 + d, z1 + d}

  defp dot({ax, ay, az}, {bx, by, bz}), do: ax * bx + ay * by + az * bz
  defp scale({x, y, z}, k), do: {x * k, y * k, z * k}
  defp add({ax, ay, az}, {bx, by, bz}), do: {ax + bx, ay + by, az + bz}
  defp subtract({ax, ay, az}, {bx, by, bz}), do: {ax - bx, ay - by, az - bz}
end
