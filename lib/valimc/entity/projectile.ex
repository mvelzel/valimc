defmodule Valimc.Entity.Projectile do
  @moduledoc """
  The projectile bodies (VMC-037o): arrows, spectral ones (VMC-034z), thrown snowballs, eggs, ender
  pearls and splash potions, small, large and dragon fireballs, wither skulls,
  wind charges (a player's and a breeze's, VMC-043m5), eyes of ender and a
  llama's spit. Each is a `Valimc.Entity.Body` of kind `:object` whose data holds
  what vanilla's `Projectile` and its subclass keep between ticks: the owner
  (`%{uuid, id, player}`, its network id for the spawn packet), the ticks
  lived, the water and left-owner flags the kernel reads, the fire it burns
  with, and the type's own fields (an arrow's ground state, pickup rule,
  damage and critical flag, a thrown item's stack, a fireball's
  acceleration and explosion power, an eye's target and life, a firework
  rocket's item and life, `Valimc.Entity.FireworkRocket`).

  `input/3` is the kernel's input of a body (`Physics.Kernel.projectiles/5`)
  and `advance/2` the body after the kernel's step; `shoot/4` and
  `from_rotation/6` are vanilla's `Projectile.shoot` and `shootFromRotation`
  (the throws, the bow and crossbow, a mob's aim).
  """
  alias Valimc.Data.{EntityTypes, Float32, Mth}
  alias Valimc.Entity.Body
  alias Valimc.Living.Enchant
  alias Valimc.Protocol.ItemStack

  @arrow "minecraft:arrow"
  @spectral "minecraft:spectral_arrow"
  # A thrown trident (VMC-043b2: a drowned's) is an arrow of its own.
  @trident "minecraft:trident"
  @arrows [@arrow, @spectral, @trident]
  @eye "minecraft:eye_of_ender"
  @pearl "minecraft:ender_pearl"
  @thrown ~w(minecraft:snowball minecraft:ice_ball minecraft:egg minecraft:ender_pearl
             minecraft:splash_potion minecraft:lingering_potion minecraft:experience_bottle)
  @skull "minecraft:wither_skull"
  @fireballs [
    @skull | ~w(minecraft:small_fireball minecraft:fireball minecraft:dragon_fireball)
  ]
  @charges ~w(minecraft:wind_charge minecraft:breeze_wind_charge)
  @bullet "minecraft:shulker_bullet"
  @rocket "minecraft:firework_rocket"
  @spit "minecraft:llama_spit"
  # Those another projectile can hit (`isPickable`): `#redirectable_projectile` and the bullet.
  @hittable ["minecraft:fireball", @bullet | @charges]
  @types [@eye, @bullet, @rocket, @spit | @arrows ++ @thrown ++ @fireballs ++ @charges]

  @items %{
    @arrow => "arrow",
    @spectral => "spectral_arrow",
    @trident => "trident",
    @eye => "ender_eye",
    "minecraft:snowball" => "snowball",
    "minecraft:ice_ball" => "ice_ball",
    "minecraft:egg" => "egg",
    "minecraft:ender_pearl" => "ender_pearl",
    "minecraft:splash_potion" => "splash_potion",
    "minecraft:lingering_potion" => "lingering_potion",
    "minecraft:experience_bottle" => "experience_bottle",
    "minecraft:small_fireball" => "fire_charge",
    "minecraft:fireball" => "fire_charge",
    @rocket => "firework_rocket"
  }

  @radians_to_degrees 57.2957763671875

  @doc "The projectile types."
  def types, do: @types

  @doc "Whether `type` is a projectile's."
  def projectile?(type), do: type in @types

  @doc """
  Whether an attack or an explosion makes a projectile of `type` its own
  (`#redirectable_projectile`).
  """
  def redirectable?(type),
    do: projectile?(type) and EntityTypes.tag?(type, "redirectable_projectile")

  @doc """
  Whether another projectile can hit one of `type` (`Projectile.isPickable`):
  those it can turn, and a shulker's bullet, which breaks.
  """
  def hittable?(type), do: type in @hittable

  @doc "Whether one of `type` passes through what has no physics (a shulker's bullet)."
  def passes_bullets?(type), do: fireball?(type) or type == @bullet

  @doc """
  `body` turned by an attack or by another projectile
  (`Projectile.deflect`): it flies at `velocity`, or on as it did for nil, as
  `owner`'s. A wind charge isn't turned in its first five ticks.
  """
  def turned(%Body{type: "minecraft:wind_charge", data: %{age: age}}, _velocity, _owner)
      when age < 5,
      do: nil

  def turned(%Body{data: data} = body, velocity, owner) do
    data = %{data | owner: owner}
    data = if data[:acceleration], do: %{data | acceleration: 0.1}, else: data
    impulse(%{body | velocity: velocity || body.velocity, data: data})
  end

  @doc "Whether `type` is a fireball's or a wind charge's (`AbstractHurtingProjectile`)."
  def fireball?(type), do: type in @fireballs or type in @charges

  @doc "Whether `type` is a wind charge's (`AbstractWindCharge`)."
  def wind_charge?(type), do: type in @charges

  @doc "A type's data and its defaults (`Body.new/1`)."
  def data(type) do
    common = %{
      owner: nil,
      age: 0,
      world_tick: nil,
      in_water: false,
      left_owner: false,
      fire: 0,
      impulse: 0
    }

    Map.merge(common, own_data(type))
  end

  defp own_data(@arrow),
    do: %{
      in_ground: false,
      last_state: -1,
      life: 0,
      shake: 0,
      pickup: :disallowed,
      damage: 2.0,
      crit: false,
      item: item(@arrow),
      sound: "minecraft:entity.arrow.hit",
      weapon: nil,
      # A tipped arrow's effects on what it hits (`{id, rung}`, a stray's
      # slowness, VMC-043b) and the colour it shows, -1 for none.
      effects: [],
      color: -1,
      # Piercing (VMC-037q): the bodies it may pass through, and the network
      # ids it has passed (`piercingIgnoreEntityIds`).
      pierce: 0,
      pierced: []
    }

  # `SpectralArrow`: how long what it hits glows.
  defp own_data(@spectral),
    do: Map.merge(own_data(@arrow), %{item: item(@spectral), duration: 200})

  # `ThrownTrident`: eight damage whatever its speed, its own sound in the
  # ground, and whether it has dealt its damage (it then passes through).
  defp own_data(@trident),
    do:
      Map.merge(own_data(@arrow), %{
        damage: 8.0,
        item: item(@trident),
        sound: "minecraft:item.trident.hit_ground",
        dealt: false,
        # Loyalty (VMC-037q): its return acceleration, and whether it is on
        # its way back (`isNoPhysics`).
        loyalty: 0,
        returning: false
      })

  defp own_data(@eye), do: %{item: item(@eye), target: nil, life: 0, survive: true}
  defp own_data(@bullet), do: Valimc.Entity.ShulkerBullet.data()
  defp own_data(@rocket), do: Valimc.Entity.FireworkRocket.data()
  defp own_data(@spit), do: %{}
  defp own_data("minecraft:fireball"), do: %{acceleration: 0.1, power: 1}
  defp own_data(@skull), do: %{acceleration: 0.1, dangerous: false}
  defp own_data(type) when type in @fireballs, do: %{acceleration: 0.1}
  defp own_data(type) when type in @charges, do: %{acceleration: 0.0}
  defp own_data(type) when type in @thrown, do: %{item: item(type)}

  defp item(type), do: ItemStack.new(Map.fetch!(@items, type))

  @doc "Whether a projectile is an arrow, spectral or not (a trident is not)."
  def arrow?(type), do: type in [@arrow, @spectral]

  @doc "The arrow `stack` flies as (`ArrowItem.createArrow`), or nil when it is none."
  def arrow_of(%ItemStack{item_id: id}), do: arrow_item(id)

  for {item, type} <- [
        {"arrow", @arrow},
        {"tipped_arrow", @arrow},
        {"spectral_arrow", @spectral}
      ],
      do: defp(arrow_item(unquote(Valimc.Protocol.ItemTypes.id(item))), do: unquote(type))

  defp arrow_item(_id), do: nil

  @doc "The effects `{id, rung}` arrow `body` gives what it hurts (`doPostHurtEffects`)."
  def effects(%Body{type: @spectral, data: %{duration: duration}}),
    do: [{Valimc.Data.EffectTypes.id("glowing"), {duration, 0, false, true, true}}]

  def effects(%Body{data: %{effects: effects}}), do: effects

  @doc "Whether type `type` is an `AbstractArrow`: arrows and tridents."
  def arrow_like?(type), do: type in @arrows

  @doc "The item a projectile shows (and an arrow drops), as `getItem` / `getPickupItem`."
  def stack(%Body{data: %{item: stack}}), do: stack
  def stack(%Body{type: type}), do: if(@items[type], do: item(type))

  @doc """
  A new projectile body of `type` from `owner` (`%{uuid, id, player}` or
  nil) carrying `stack` (the thrown or shot item, one of it).
  """
  def new(type, owner, stack \\ nil) do
    {:ok, body} = Body.new(type)
    data = %{body.data | owner: owner}

    data =
      if stack != nil and Map.has_key?(data, :item), do: %{data | item: one(stack)}, else: data

    # A tipped arrow carries its potion's effects at its duration scale and
    # shows the potion's colour (VMC-034o, `Arrow.setPotionContents`).
    data =
      if type == @arrow and stack != nil and
           stack.item_id == ItemStack.new("tipped_arrow").item_id do
        contents = Valimc.Protocol.PotionContents.of(stack)
        scale = Valimc.Protocol.PotionContents.duration_scale(stack)

        effects =
          for {id, [rung | _]} <- Valimc.Protocol.PotionContents.effects(contents, scale),
              do: {id, rung}

        color =
          if effects == [] and contents.color == nil,
            do: -1,
            else: Valimc.Protocol.PotionContents.color(contents)

        %{data | effects: effects, color: color}
      else
        data
      end

    # `AbstractArrow.setOwner`: a player's arrow may be picked up.
    data =
      if type in @arrows and match?(%{player: true}, owner),
        do: %{data | pickup: :allowed},
        else: data

    %{body | data: data}
  end

  defp one(%ItemStack{} = stack), do: %{stack | count: 1}

  @doc """
  `EyeOfEnder.signalTo`: an eye at `position` heads for `target`, or, past 12
  blocks across, for the point 12 blocks toward it and 8 up; it breaks on
  arrival one time in five (`surviveAfterDeath`).
  """
  def signal_to(%Body{type: @eye, data: data} = body, {x, y, z}, {tx, _, tz} = target) do
    {dx, dz} = {tx - x, tz - z}
    distance = :math.sqrt(dx * dx + dz * dz)

    target =
      if distance > 12.0,
        do: {x + dx / distance * 12.0, y + 8.0, z + dz / distance * 12.0},
        else: target

    %{body | data: %{data | target: target, life: 0, survive: :rand.uniform(5) > 1}}
  end

  ## Shooting

  @doc """
  `Projectile.shoot`: the body moving along `direction` at `power`, with
  `uncertainty`'s noise (`random.triangle(0, 0.0172275 * uncertainty)` per
  axis), turned to its motion.
  """
  def shoot(%Body{} = body, direction, power, uncertainty) do
    spread = 0.0172275 * uncertainty
    noise = for _ <- 1..3, do: spread * (:rand.uniform() - :rand.uniform())
    {x, y, z} = normalize(direction)
    [nx, ny, nz] = noise
    p = Float32.round(power)
    velocity = {(x + nx) * p, (y + ny) * p, (z + nz) * p}
    {yaw, pitch} = facing(velocity)
    data = if Map.has_key?(body.data, :life), do: %{body.data | life: 0}, else: body.data
    %{body | velocity: velocity, yaw: yaw, pitch: pitch, data: impulse(data)}
  end

  @doc """
  `Projectile.shootFromRotation`: shot along `{pitch, yaw}` (plus `offset`
  to the pitch) at `power`, then given the shooter's `movement` (`{velocity,
  on_ground}`: its vertical part only off the ground).
  """
  def from_rotation(%Body{} = body, {pitch, yaw}, offset, power, uncertainty, movement) do
    radians = Float32.round(:math.pi() / 180.0)
    yr = Float32.round(yaw * radians)
    xr = Float32.round(pitch * radians)
    xd = Float32.round(-Mth.sin(yr) * Mth.cos(xr))
    yd = Float32.round(-Mth.sin(Float32.round(Float32.round(pitch + offset) * radians)))
    zd = Float32.round(Mth.cos(yr) * Mth.cos(xr))
    body = shoot(body, {xd, yd, zd}, power, uncertainty)
    {{mx, my, mz}, on_ground} = movement
    {vx, vy, vz} = body.velocity
    %{body | velocity: {vx + mx, vy + if(on_ground, do: 0.0, else: my), vz + mz}}
  end

  @doc "A body's rotation toward its motion, as `shoot` sets it."
  def facing({x, y, z}) do
    horizontal = :math.sqrt(x * x + z * z)

    {Float32.round(atan2(x, z) * @radians_to_degrees),
     Float32.round(atan2(y, horizontal) * @radians_to_degrees)}
  end

  defp atan2(y, x) when y == 0 and x == 0, do: 0.0
  defp atan2(y, x), do: :math.atan2(y, x)

  @doc "`Vec3.normalize`."
  def normalize({x, y, z}) do
    d = :math.sqrt(x * x + y * y + z * z)
    if d < Float32.round(1.0e-5), do: {0.0, 0.0, 0.0}, else: {x / d, y / d, z / d}
  end

  @doc "The body marked for an immediate update (vanilla's `needsSync`)."
  def impulse(%Body{data: data} = body), do: %{body | data: impulse(data)}
  def impulse(%{impulse: n} = data), do: %{data | impulse: n + 1}

  ## The kernel

  @doc """
  The kernel input of projectile `body` at `position` with three floats of
  its random (`Physics.Kernel.projectiles/5`), the network ids it flies past
  (`spared`) and its owner's, with all that is one with it (`own`).
  """
  def input(%Body{type: type, data: d} = body, position, random, spared \\ [], own \\ nil) do
    state =
      {position, body.velocity, {body.yaw * 1.0, body.pitch * 1.0}, d.age,
       {d.in_water, Map.get(d, :in_ground, false), d.left_owner}, Map.get(d, :last_state, -1)}

    %{width: width, height: height} = EntityTypes.fetch(type)
    # A piercing arrow passes what it pierced (VMC-037q).
    past = spared ++ Map.get(d, :pierced, [])
    own = own || List.wrap(d.owner && d.owner.id)
    {state, kind(body), {width * 1.0, height * 1.0}, random, {own, past}}
  end

  defp kind(%Body{type: type} = body) when type in [@arrow, @spectral],
    do: {:arrow, gravity(body, 0.05)}

  # A trident's water inertia (0.99F), and no entity hits once it dealt damage.
  defp kind(%Body{type: @trident, data: d} = body),
    do: {:arrow, {gravity(body, 0.05), Float32.round(0.99), not d.dealt}}

  defp kind(%Body{type: type} = body)
       when type in ["minecraft:splash_potion", "minecraft:lingering_potion"],
       do: {:throwable, gravity(body, 0.05)}

  defp kind(%Body{type: "minecraft:experience_bottle"} = body),
    do: {:throwable, gravity(body, 0.07)}

  # A bubble column carries a pearl as it does any body.
  defp kind(%Body{type: @pearl} = body), do: {:throwable, {gravity(body, 0.03), true}}
  defp kind(%Body{type: type} = body) when type in @thrown, do: {:throwable, gravity(body, 0.03)}
  defp kind(%Body{type: @eye, data: data}), do: {:eye, data.target}
  defp kind(%Body{type: @bullet} = body), do: Valimc.Entity.ShulkerBullet.kind(body)
  defp kind(%Body{type: @rocket, data: %{attached: %{}}}), do: {:rocket, :attached}
  defp kind(%Body{type: @rocket, data: data}), do: {:rocket, data.angle}

  defp kind(%Body{type: type, data: data}) when type in @charges,
    do: {:wind, data.acceleration * 1.0}

  defp kind(%Body{type: @spit} = body), do: {:spit, gravity(body, 0.06)}
  # `WitherSkull.getInertia`: a dangerous one flies slowly.
  defp kind(%Body{type: @skull, data: %{dangerous: true} = data}),
    do: {:hurting, {data.acceleration, 0.73}}

  defp kind(%Body{data: data}), do: {:hurting, data.acceleration}

  defp gravity(%Body{no_gravity: true}, _), do: 0.0
  defp gravity(_body, gravity), do: gravity

  @doc """
  The body after the kernel's step `state` (`{position, velocity, {yaw,
  pitch}, age, {in_water, in_ground, left_owner}, last_state}`), burning `fire`
  ticks more (`burn/3`).
  """
  def advance(%Body{type: type, data: d} = body, state, fire) do
    {_, velocity, {yaw, pitch}, age, {in_water, in_ground, left_owner}, last} = state
    data = %{d | age: age, in_water: in_water, left_owner: left_owner, fire: fire}

    data =
      cond do
        type in @arrows ->
          %{data | in_ground: in_ground, last_state: last, shake: max(data.shake - 1, 0)}

        # A rocket's horizontal collision (VMC-044e6), and the web or powder
        # snow it is in.
        type == @rocket ->
          Map.merge(data, %{in_ground: in_ground, last_state: last})

        true ->
          data
      end

    %{body | velocity: velocity, yaw: yaw, pitch: pitch, data: data}
  end

  @doc """
  How long `body` still burns after a tick, and the cells of powder snow and
  cauldrons that put it out: `steps` is what its way met, `rain` a function
  telling whether it stands in rain. What flies meets its way before a tick of
  its fire passes, a rocket after; an arrow in the ground burns on until
  something puts it out.
  """
  def burn(%Body{type: @skull}, _steps, _rain), do: {0, []}

  def burn(%Body{type: type, data: %{fire: fire} = d}, steps, rain) do
    immune = EntityTypes.fetch(type).fire_immune

    {fire, doused} =
      cond do
        type in @arrows ->
          fire = if d.in_water, do: 0, else: fire
          {fire, doused} = met(fire, steps, immune, rain)
          {if(d.in_ground, do: fire, else: passed(fire, immune)), doused}

        type == @rocket and d[:attached] == nil ->
          met(passed(fire, immune), steps, immune, rain)

        type in [@bullet, @spit, @eye, @rocket] ->
          {passed(fire, immune), []}

        true ->
          {fire, doused} = met(fire, steps, immune, rain)
          {passed(fire, immune), doused}
      end

    # `AbstractHurtingProjectile.shouldBurn`.
    if type in ["minecraft:small_fireball", "minecraft:fireball"],
      do: {max(fire, 20), doused},
      else: {fire, doused}
  end

  defp met(0, [], _immune, _rain), do: {0, []}

  defp met(fire, steps, immune, rain),
    do: Valimc.Entity.ItemBurning.lit(fire, steps, immune, rain)

  defp passed(_fire, true), do: 0
  defp passed(fire, false), do: max(fire - 1, 0)

  ## Entity data

  @doc "The type's own entity data values, with vanilla's defaults (`Body.values/1`)."
  def values(%Body{type: @spectral, data: d}) do
    flags = if d.crit, do: 1, else: 0

    [
      {:arrow_flags, flags, 0},
      {:arrow_pierce_level, Map.get(d, :pierce, 0), 0},
      {:arrow_in_ground, d.in_ground, false}
    ]
  end

  def values(%Body{type: @arrow, data: d} = body),
    do: values(%{body | type: @spectral}) ++ [{:arrow_color, d.color, -1}]

  def values(%Body{type: @trident, data: d} = body) do
    foil = map_size(Map.get(d.item.components, "minecraft:enchantments", %{})) > 0

    values(%{body | type: @arrow}) ++
      [{:trident_loyalty, Map.get(d, :loyalty, 0), 0}, {:trident_foil, foil, false}]
  end

  # Thrown items and eyes are given their stack when made, which vanilla
  # always sends (an item stack never equals the defined default).
  def values(%Body{type: type, data: d}) when type in @thrown, do: [{:thrown_item, d.item, nil}]
  def values(%Body{type: @eye, data: d}), do: [{:eye_item, d.item, nil}]

  def values(%Body{type: @rocket, data: d}),
    do: [
      {:firework_item, d.item, nil},
      {:firework_attached, d[:attached] && d.attached.id, nil},
      {:firework_shot_at_angle, d.angle, false}
    ]

  def values(%Body{type: @skull, data: d}),
    do: [{:wither_skull_dangerous, d.dangerous, false}]

  def values(_body), do: []

  @doc """
  An arrow fired from `weapon` (the `AbstractArrow` constructor's
  `firedFromWeapon`, VMC-037q): it keeps the weapon, pierces as many bodies
  as the weapon's `projectile_piercing` effects give for the ammunition
  `arrow`, and takes the weapon's `projectile_spawned` effects (Flame sets it
  alight for 100 seconds). It starts `at` that place, which requirements ask for.
  """
  def arm(body, weapon, arrow, at)
  def arm(%Body{} = body, nil, _arrow, _at), do: body

  def arm(%Body{data: d} = body, %ItemStack{} = weapon, %ItemStack{} = arrow, at) do
    levels = Enchant.levels(weapon)

    pierce =
      max(
        0,
        trunc(
          Enchant.value(
            :projectile_piercing,
            levels,
            %{tool: arrow.item_id, stack: arrow},
            0
          )
        )
      )

    spawned(%{body | data: %{d | weapon: weapon, pierce: min(pierce, 127)}}, levels, at)
  end

  # `Projectile.applyOnProjectileSpawned`: what burns it at once, the rest (`enchanted`) once
  # it is in the world.
  defp spawned(%Body{data: d} = body, levels, at) do
    actions = Enchant.entity_hook(:projectile_spawned, levels, %{this: view(body, at)})
    {fires, later} = Enum.split_with(actions, &match?({:ignite, _}, &1))

    fire =
      Enum.reduce(fires, d.fire, fn {:ignite, seconds}, fire ->
        max(fire, floor(Float32.round(seconds) * 20))
      end)

    data = %{d | fire: fire}
    %{body | data: if(later == [], do: data, else: Map.put(data, :enchanted, later))}
  end

  @doc "The body `at` its place (or nil where nobody knows) as requirements read it."
  def view(%Body{type: type}, at) do
    who = at && Enchant.known(type, at)
    Enchant.entity(type_id: EntityTypes.id(type), who: who)
  end

  @doc """
  A thrown trident of `item` (`ThrownTrident(level, owner, item)`,
  VMC-037q): its item and its loyalty (`trident_return_acceleration`).
  """
  def trident(owner, %ItemStack{} = item, at \\ nil) do
    body = new(@trident, owner, item)
    levels = Enchant.levels(item)

    loyalty =
      Enchant.value(:trident_return_acceleration, levels, %{this: view(body, at)}, 0.0)
      |> trunc()
      |> max(0)
      |> min(127)

    spawned(%{body | data: %{body.data | item: item, loyalty: loyalty}}, levels, at)
  end

  @doc "The on-fire flag (shared flag bit 0) of a burning projectile."
  def burning?(%Body{data: %{fire: fire}}), do: fire > 0

  @doc "Who an `owner` is behind a hit of what it shot or lit, as a hit's `attacker`."
  def attacker(owner),
    do: %{
      uuid: owner.uuid,
      entity_id: owner.id,
      player: owner.player,
      creative: owner[:creative] == true,
      may_build: Map.get(owner, :may_build, true),
      type: owner[:type] || if(owner.player, do: "minecraft:player"),
      mainhand: nil,
      luck: Map.get(owner, :luck, 0.0)
    }

  @doc "What a lit TNT keeps of the `attacker` who lit it, an owner, or nil (VMC-097b)."
  def lighter(%{uuid: uuid, entity_id: id} = attacker) do
    attacker
    |> Map.take([:creative, :type])
    |> Map.merge(%{uuid: uuid, id: id, player: attacker[:player] == true})
  end

  def lighter(_attacker), do: nil

  @doc "The spawn packet's data: the owner's network id, or 0 (`Projectile.getAddEntityPacket`)."
  def spawn_data(%Body{type: @eye}), do: 0
  def spawn_data(%Body{data: %{owner: %{id: id}}}), do: id
  def spawn_data(_body), do: 0
end
