defmodule Valimc.World.Projectiles do
  @moduledoc """
  What a region owner's projectiles do each tick (VMC-037o): one kernel call
  moves them all (`Physics.Kernel.projectiles/5`), then each step is planned
  here as vanilla's `onHit` overrides plan it:

  - **Arrows** (`AbstractArrow`): a stuck arrow counts down its 1200 ticks
    and falls when its block goes; an arrow that hits a block sticks with its
    hit sound; one that hits an entity deals `ceil(speed × damage)` (a
    critical one up to half again) through the hurt path and is gone, or,
    when the hit does not take, bounces back at a tenth of its speed.
  - **Thrown items**: a hit entity takes the throw (`thrown`, 3 for a blaze
    from a snowball, else 0), then a snowball breaks, an egg may hatch
    chickens (1 in 8, four 1 in 32 of those), an ender pearl teleports its
    owner to where it was, a splash potion applies its effects within four
    blocks, scaled by distance, and a bottle o' enchanting gives experience.
  - **Fireballs**: a small fireball sets what it hits on fire (5 seconds, 5
    damage) or lights the block it hits; a large one hits for 6 and
    explodes (power 1, fire and block damage as `mobGriefing` allows); the
    dragon's leaves a dragon's breath cloud where it lands.
  - **Wind charges** (VMC-043m5) hit for 1 and burst where they are, or a
    quarter of a block off the face they hit: a push, no damage
    (`Explosion.wind_charge/3`). They fly past end crystals.
  - **Wither skulls** (VMC-045b2a) hit for 8, wither what they hurt on
    normal and hard, and explode with power 1; what one kills heals its
    wither by 5. A blue one's blast treats hard blocks as soft.
  - **A llama's spit** (VMC-046c1) hits for 1 what it passes through and is
    gone on a block, in water and inside a full block.
  - **Eyes of ender** drift toward their target for 80 ticks, then drop as
    an item (four times in five) or shatter.
  - **Firework rockets** (VMC-044e6): the launch sound on their first tick;
    they explode on an entity they hit, on a block when they have bursts, or
    past their lifetime: event 17, then `{:rocket_blast, body, position}`,
    whose damage (`FireworkRocket.hurts/4`) the owner deals.

  A projectile hits another as it hits any body (VMC-060b1): a fireball or wind
  charge flies on along the look of whoever sent what hit it (`turns/3`), a
  shulker's bullet breaks.

  A breeze turns every projectile but a wind charge back
  (`#deflects_projectiles`), with its sound, unless it was the last to do so.

  A plan is `{:keep, body, position, effects}`, `{:remove, effects}` or
  `{:hurt, target, hit, then}`: the owner applies the hit and calls `then`
  with whether it took, which gives a plan. Effects are `{:sound, name,
  source, position, volume, pitch}`, `{:sound_of, id, name, source, position}`
  (one that follows entity `id`), `{:event, id, event, position}` (an
  entity event shown before the projectile goes), `{:level_event, cell,
  type, data}`, `{:spawn, record}`, `{:explode, explosion}`, `{:fire, cell}`,
  `{:player, uuid, message}`, `{:splash, body, location}`, `{:soak, body, location}`, `{:douse, cells}`,
  `{:light_campfire, cell}`, `{:cloud, record}` and `{:effects, target,
  actions, hit}` (a shulker bullet's Levitation on what it hurt), and `{:enchanted,
  actions, position}`, what its weapon's enchantments do (Channeling's lightning, VMC-039d).
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{EntityTypes, Float32, Grid}
  alias Valimc.Entity.{Body, FireworkRocket, Projectile, ShulkerBullet, Store}
  alias Valimc.Living.{DamageSource, Enchant}
  alias Valimc.Physics.Kernel
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.{EntityPortals, Loose}
  alias Valimc.World.Portal.Contact
  alias Valimc.World.Scoreboard.Allies

  @balls ~w(minecraft:snowball minecraft:ice_ball)
  @arrow "minecraft:arrow"
  @fireball "minecraft:fireball"
  @spectral "minecraft:spectral_arrow"
  @trident "minecraft:trident"
  @eye "minecraft:eye_of_ender"
  @bullet "minecraft:shulker_bullet"
  @rocket "minecraft:firework_rocket"
  @charges ~w(minecraft:wind_charge minecraft:breeze_wind_charge)
  @breeze "minecraft:breeze"
  @spit "minecraft:llama_spit"
  @skull "minecraft:wither_skull"
  # A bullet's Levitation: ten seconds (`MobEffectInstance(LEVITATION, 200)`).
  @levitation {:add, Valimc.Data.EffectTypes.id("levitation"), [{200, 0, false, true, true}]}
  # `AbstractArrow.tickDespawn` and `SHAKE_TIME`.
  # `ThrownExperienceBottle`'s splash colour.
  @bottle_color -13_083_194

  @despawn 1200
  @shake 7

  @doc """
  One kernel tick of the projectile `bodies` (`[{id, entry}]`) against
  `targets` (`%{id, position, box}`): `[{id, entry, result}]`.
  """
  def step([], _targets, _border, _fast_lava), do: []

  def step(bodies, targets, border, fast_lava) do
    # A shulker's bullet steers toward its target, if it still finds it.
    bodies =
      Enum.map(bodies, fn
        {id, %{body: %Body{type: @bullet} = body} = entry} ->
          {id, %{entry | body: ShulkerBullet.prepare(body, bullet_target(body, targets))}}

        {id, %{body: %Body{type: @rocket, data: %{attached: %{uuid: uuid}}}} = entry} ->
          {id, pulled(entry, Enum.find(targets, &(Map.get(&1, :uuid) == uuid)))}

        other ->
          other
      end)

    # A loyal trident on its way back flies without the kernel (VMC-037q).
    {loyal, bodies} = Enum.split_with(bodies, fn {_, entry} -> returns?(entry.body) end)

    shots = for %{type: type} = target <- targets, Projectile.hittable?(type), do: target

    wholes =
      for %{dragon_part: 0, whole: {id, box}} = part <- targets, do: %{part | id: id, box: box}

    inputs =
      Enum.map(bodies, fn {_, %{entity: e, body: body}} ->
        random = {float(), float(), float()}
        own = own(body, targets, wholes)

        passed =
          spared(body, targets) ++
            passed_shots(e.entity_id, body, shots) ++
            for(%{id: id} <- wholes, id not in own, do: id)

        Projectile.input(body, {e.x * 1.0, e.y * 1.0, e.z * 1.0}, random, passed, own)
      end)

    kernel_targets =
      for %{id: id, position: {x, y, z}, box: box} <- wholes ++ targets,
          do:
            {id, {x * 1.0, y * 1.0, z * 1.0},
             box |> Tuple.to_list() |> Enum.map(&(&1 * 1.0)) |> List.to_tuple()}

    {:ok, results} =
      Kernel.projectiles(Valimc.World.View.new(), inputs, kernel_targets, border, fast_lava)

    for({{id, entry}, result} <- Enum.zip(bodies, results), do: {id, entry, result}) ++
      for {id, entry} <- loyal, do: {id, entry, return_step(entry, targets)}
  end

  # Whom one that has not left its owner flies past, and whose boxes it has to
  # leave (`Projectile.checkLeftOwner`, `canHitEntity`): the owner's vehicle
  # and all in it, a dragon's parts (`isPartOfSameEntityGraph`).
  defp own(%Body{data: %{left_owner: false, owner: %{id: id}}}, targets, wholes) do
    parts = for %{whole: {^id, _}, id: part} <- targets, do: part

    if parts != [],
      do: [id | parts],
      else: aboard([root(id, targets)], targets) -- Enum.map(wholes, & &1.id)
  end

  defp own(_body, _targets, _wholes), do: []

  defp root(id, targets) do
    case Enum.find(targets, &(id in Map.get(&1, :riders, []))) do
      %{id: vehicle} when vehicle != id -> root(vehicle, targets)
      _ -> id
    end
  end

  defp aboard([], _targets), do: []

  defp aboard(ids, targets) do
    riders = for %{id: id, riders: riders} <- targets, id in ids, rider <- riders, do: rider
    ids ++ aboard(riders, targets)
  end

  # A rocket attached to a glider goes where its hand is, as fast
  # (VMC-046e); one whose player is gone stays where it was.
  defp pulled(%{entity: e, body: body} = entry, %{pull: pull, position: {x, y, z}}) do
    {hx, hy, hz} = pull.hand
    entity = %{e | x: x + hx, y: y + hy, z: z + hz}
    %{entry | entity: entity, body: %{body | velocity: pull.velocity}}
  end

  defp pulled(%{body: body} = entry, _player),
    do: %{entry | body: %{body | velocity: {0.0, 0.0, 0.0}}}

  # A wind charge flies past an end crystal (`AbstractWindCharge.canHitEntity`).
  defp spared(%Body{type: type}, targets) when type in @charges,
    do: for(%{type: "minecraft:end_crystal", id: id} <- targets, do: id)

  # The players a player's arrow or trident flies past, as `pvp` or their team
  # spares them (`AbstractArrow.canHitEntity`).
  defp spared(%Body{type: type, data: %{owner: %{player: true, uuid: owner}}}, targets)
       when type in [@arrow, @spectral, @trident] do
    for %{type: "minecraft:player", id: id, uuid: uuid} <- targets,
        uuid != owner,
        not Allies.harmable?(owner, uuid),
        do: id
  end

  defp spared(_body, _targets), do: []

  # The projectiles one flies past: itself, a bullet for what has physics
  # (`noPhysics`), and one wind charge for another.
  defp passed_shots(id, %Body{type: type}, shots) do
    for shot <- shots,
        shot.id == id or (shot.type == @bullet and Projectile.passes_bullets?(type)) or
          (shot.type in @charges and type in @charges),
        do: shot.id
  end

  # `ThrownTrident.tick`: a trident with Loyalty that has dealt its damage (or
  # is already on its way) and has an owner turns back to it.
  defp returns?(%Body{type: @trident, data: d}),
    do: Map.get(d, :loyalty, 0) > 0 and (d.dealt or d.returning) and d.owner != nil

  defp returns?(_body), do: false

  # Its tick on the way back: toward the owner's eyes at 0.05 per level of
  # loyalty, without physics (`setNoPhysics`), with the air's or water's drag
  # and no gravity; `{:returning, :lost}` when the owner is not here to
  # return to (`isAcceptibleReturnOwner`).
  defp return_step(%{entity: e, body: %Body{data: d} = body}, targets) do
    case Enum.find(targets, &(&1.id == d.owner.id)) do
      %{position: {ox, oy, oz}} = owner ->
        loyalty = d.loyalty
        eye = oy + eye_height(owner)
        {vx, vy, vz} = {ox - e.x, eye - e.y, oz - e.z}
        length = :math.sqrt(vx * vx + vy * vy + vz * vz)

        {nx, ny, nz} =
          if length < 1.0e-4, do: {0.0, 0.0, 0.0}, else: {vx / length, vy / length, vz / length}

        y = e.y + vy * 0.015 * loyalty
        accel = 0.05 * loyalty
        {mx, my, mz} = body.velocity
        {mx, my, mz} = {mx * 0.95 + nx * accel, my * 0.95 + ny * accel, mz * 0.95 + nz * accel}
        position = {e.x + mx, y + my, e.z + mz}
        drag = Float32.round(0.99)
        velocity = {mx * drag, my * drag, mz * drag}
        yaw = :math.atan2(-mx, -mz) * 180.0 / :math.pi()
        pitch = :math.atan2(my, :math.sqrt(mx * mx + mz * mz)) * 180.0 / :math.pi()

        state =
          {position, velocity, {Float32.round(yaw), Float32.round(pitch)}, d.age + 1,
           {false, false, true}, -1}

        {:returning, state, not d.returning}

      nil ->
        {:returning, :lost}
    end
  end

  defp eye_height(%{box: {_, y0, _, _, y1, _}}), do: (y1 - y0) * 0.9
  defp eye_height(_target), do: 1.62

  @doc "The target of shulker bullet `body` among `targets` (by uuid), or nil."
  def bullet_target(%Body{data: %{target: {_, uuid}}}, targets),
    do: Enum.find(targets, &(Map.get(&1, :uuid) == uuid))

  def bullet_target(_body, _targets), do: nil

  # A Java `nextFloat`: 24 uniform bits.
  defp float, do: (:rand.uniform(16_777_216) - 1) / 16_777_216

  @doc """
  The plan of one step. `targets` maps a target's network id to `%{ref,
  position, type, uuid}`; `context` holds `mob_griefing`, `difficulty`,
  the target list (`targets`) and a block reader (`read`).
  """
  def plan(%{entity: e, body: %Body{data: d}}, {:returning, :lost}, _targets, _context) do
    drop =
      if d.pickup == :allowed,
        do: [{:spawn, item_record(d.item, {e.x, e.y, e.z}, 0.1)}],
        else: []

    {:remove, drop}
  end

  def plan(%{entity: e, body: body}, {:returning, state, started}, _targets, _context) do
    {position, _, _, _, _, _} = state
    {fire, _} = Projectile.burn(body, [], fn -> false end)
    body = Projectile.advance(body, state, fire)
    body = %{body | data: %{body.data | returning: true, dealt: true}}

    sound =
      if started,
        do: [{:sound, "minecraft:item.trident.return", "neutral", {e.x, e.y, e.z}, 10.0, 1.0}],
        else: []

    {:keep, Projectile.impulse(body), position, sound}
  end

  def plan(%{entity: e, body: body}, result, targets, context) do
    old = {e.x, e.y, e.z}
    # The projectile itself, the direct entity of its hits.
    me = %{uuid: e.uuid, entity_id: e.entity_id, player: false, type: body.type, mainhand: nil}
    context = Map.put(context, :me, me)

    case result do
      {:ok, state, hit, _met, loosened} ->
        {position, _, _, _, _, _} = state
        {fire, _doused} = burned(body, result)
        body = Projectile.advance(body, state, fire)
        {_, y, _} = position

        cond do
          y < Grid.min_y() - 64 ->
            {:remove, []}

          # `AbstractHurtingProjectile.killIfTooHigh`: far above the world.
          Projectile.fireball?(body.type) and floor(e.y) > top() + 30 ->
            lost(body, old, context)

          deflector = deflector(body, hit, targets) ->
            deflected(body, hit, deflector)

          true ->
            body
            |> planned(old, position, hit, loosened, targets, context)
            |> lit(body, hit, context)
            |> block_hit(body.type, hit)
        end

      # A fireball outside loaded chunks is gone (`hasChunkAt`); the others
      # wait where they are.
      _ ->
        if Projectile.fireball?(body.type), do: {:remove, []}, else: {:keep, body, old, []}
    end
  end

  @doc """
  The projectile a step hit that this turns (`Projectile.onRedirectProjectile`):
  `{target, :look}`, along the look of whoever sent `body`, `{target, velocity}`
  for a shulker's bullet, or nil.
  """
  def turns(%{body: %Body{type: type}}, {:ok, state, hit, _, _}, targets) do
    id =
      case hit do
        {:entity, id, _} -> id
        {:entities, [{id, _} | _]} -> id
        _ -> nil
      end

    case id && targets[id] do
      %{type: other} = target ->
        cond do
          type == @eye or not Projectile.redirectable?(other) -> nil
          type == @bullet -> {target, normal(elem(state, 1))}
          true -> {target, :look}
        end

      _ ->
        nil
    end
  end

  def turns(_entry, _result, _targets), do: nil

  defp normal({x, y, z}) do
    length = :math.sqrt(x * x + y * y + z * z)

    if length < 1.0e-5,
      do: {0.0, 0.0, 0.0},
      else: {x / length, y / length, z / length}
  end

  @doc """
  What the blocks a step passed show and lose, before its hit (VMC-097h): a
  burning one put out by powder snow or a cauldron breaks or lowers it, as
  far as whoever sent it may (`Projectile.mayInteract`), with a hiss; the open
  top of a bubble column splashes.
  """
  def passed(%{body: body}, {:ok, state, _hit, {_, _, steps, bubbles}, _} = result, context)
      when steps != [] or bubbles != [] do
    {{x, y, z}, _, _, _, _, _} = state
    {fire, doused} = burned(body, result)
    may = context.mob_griefing or not mob_owned?(body)

    hiss =
      if body.data.fire > 1 and fire == 0 and not Projectile.fireball?(body.type),
        do: [
          {:sound, "minecraft:entity.generic.extinguish_fire", "neutral", {x, y, z}, 0.7,
           Float32.round(1.6 + (float() - float()) * 0.4)}
        ],
        else: []

    douse = if doused != [] and may, do: [{:doused, doused}], else: []
    hiss ++ douse ++ Enum.flat_map(bubbles, &Loose.bubbles/1)
  end

  def passed(_entry, _result, _context), do: []

  @doc """
  The portal a step went into, before its hit (VMC-097h): `{:enter, plan}`,
  which holds the projectile where the step ended, or `{:on, entry}`. Bullets,
  spit, eyes, a trident on its way back, a rocket with its glider and an arrow
  in the ground use none. `read` gives cells' states.
  """
  def portal(%{entity: e, body: body} = entry, {:ok, state, _, _, _} = result, read) do
    {position, _, _, _, _, _} = state

    if travels?(body) do
      touch = Contact.touched(&Body.box(body, &1), {e.x, e.y, e.z}, position, read)

      case EntityPortals.met(body, touch) do
        {:on, body} ->
          {:on, %{entry | body: body}}

        {:enter, body} ->
          {fire, _doused} = burned(body, result)
          {:enter, {:keep, Projectile.advance(body, state, fire), position, []}}
      end
    else
      {:on, entry}
    end
  end

  def portal(entry, _result, _read), do: {:on, entry}

  defp travels?(%Body{type: type}) when type in [@bullet, @spit, @eye], do: false
  defp travels?(%Body{type: @rocket, data: data}), do: data[:attached] == nil
  defp travels?(%Body{type: type, data: d}) when type in [@arrow, @trident], do: not d.in_ground
  defp travels?(_body), do: true

  # `Projectile.burn/3` where the step ended.
  defp burned(body, {:ok, {{_, y, _} = at, _, _, _, _, _}, _hit, {_, _, steps, _}, _}) do
    rain = fn ->
      top = y + EntityTypes.fetch(body.type).height
      Valimc.World.RainQuery.sample(at, top, Valimc.World.View.new()) == {:ok, true}
    end

    Projectile.burn(body, steps, rain)
  end

  # `killFromHeight`: a ghast's fireball, a skull and a wind charge go off, the others are gone.
  defp lost(%Body{type: type} = body, at, _context) when type in @charges, do: burst(body, at)
  defp lost(%Body{type: @fireball} = body, at, context), do: fireball_blast(body, at, context)

  defp lost(%Body{type: @skull} = body, at, context),
    do: {:remove, [{:explode, skull_blast(body, at, context)}]}

  defp lost(_body, _at, _context), do: {:remove, []}

  defp fireball_blast(body, at, context) do
    {:remove,
     [
       {:explode,
        %{
          Valimc.World.Explosion.tnt(at)
          | radius: body.data.power * 1.0,
            interacts: context.mob_griefing,
            fire: context.mob_griefing,
            frees_bees: false,
            silent: Body.silent?(body)
        }}
     ]}
  end

  # `Level.getMaxY`.
  defp top do
    {min_y, height} = Valimc.World.Dimension.bounds(Valimc.World.Dimension.current())
    min_y + height - 1
  end

  # What `body` hit that turns it back (`#deflects_projectiles`): a breeze
  # does not where it is a wind charge (`Breeze.deflection`).
  defp deflector(%Body{} = body, hit, targets) do
    id =
      case hit do
        {:entity, id, _} -> id
        {:entities, [{id, _} | _]} -> id
        _ -> nil
      end

    case targets[id] do
      nil ->
        nil

      %{type: @breeze} when body.type in @charges ->
        nil

      %{type: type} = target ->
        if EntityTypes.tag?(type, "deflects_projectiles"), do: Map.put(target, :id, id)
    end
  end

  # `ProjectileDeflection.REVERSE` at full power: back at half its speed,
  # turned about, still its owner's; a second time in a row it flies on
  # (`lastDeflectedBy`). Then the rest of an arrow's tick.
  defp deflected(%Body{data: d} = body, hit, target) do
    at =
      case hit do
        {:entity, _, at} -> at
        {:entities, [{_, at} | _]} -> at
      end

    if d[:deflected] == target.uuid do
      {:keep, rest(body), at, []}
    else
      {x, y, z} = body.velocity
      turn = Float32.round(170.0 + Float32.round(float() * 20.0))
      d = Map.put(d, :deflected, target.uuid)
      # `AbstractHurtingProjectile.onDeflection`, not by an attack.
      d = if d[:acceleration], do: %{d | acceleration: d.acceleration * 0.5}, else: d

      body = %{
        body
        | velocity: {x * -0.5, y * -0.5, z * -0.5},
          yaw: Float32.round(body.yaw + turn),
          data: d
      }

      {:keep, Projectile.impulse(rest(body)), at, deflected_sound(target)}
    end
  end

  @doc "What is heard as `target` turns a projectile back: a breeze's sound."
  def deflected_sound(%{type: @breeze} = target),
    do: [{:sound_of, target.id, "minecraft:entity.breeze.deflect", "hostile", target.position}]

  def deflected_sound(_target), do: []

  defp rest(%Body{type: type} = body) when type in [@arrow, @spectral, @trident], do: tail(body)
  defp rest(body), do: body

  # `Projectile.onHitBlock`'s `onProjectileHit` before the rest of the hit
  # (VMC-044e5): the owner rings a bell it hit properly. An eye of ender is
  # no projectile; a world border hit is none.
  defp block_hit(plan, type, {:block, at, face, cell, _, false}) when type != @eye,
    do: effect(plan, {:block_hit, cell, face, at})

  defp block_hit(plan, _type, _hit), do: plan

  # A burning projectile lights the TNT, campfire or candle it hit
  # (VMC-031c): a mob's lights only candles without `mob_griefing`
  # (`Projectile.mayInteract`).
  defp lit(plan, %Body{type: type} = body, {:block, _, _, cell, _, false}, context)
       when type != @eye do
    if Projectile.burning?(body),
      do: effect(plan, {:light, cell, context.mob_griefing or not mob_owned?(body)}),
      else: plan
  end

  defp lit(plan, _body, _hit, _context), do: plan

  defp effect({:keep, body, position, effects}, effect),
    do: {:keep, body, position, [effect | effects]}

  defp effect({:remove, effects}, effect), do: {:remove, [effect | effects]}
  defp effect(plan, _effect), do: plan

  ## Arrows

  defp planned(%Body{type: type} = body, _old, position, hit, loosened, targets, context)
       when type in [@arrow, @spectral, @trident] do
    d = body.data

    cond do
      d.in_ground and hit == nil ->
        life = if loosened, do: 0, else: d.life + 1
        # A trident stuck for more than four ticks has dealt its damage.
        d = if type == @trident and d.life > 4, do: %{d | dealt: true}, else: d

        # `ThrownTrident.tickDespawn`: a loyal trident one may pick up stays.
        stays = type == @trident and Map.get(d, :loyalty, 0) > 0 and d.pickup == :allowed

        if life >= @despawn and not stays,
          do: {:remove, []},
          else: {:keep, %{body | data: %{d | life: life}}, position, []}

      match?({:block, _, _, _, _, true}, hit) ->
        {:keep, Projectile.impulse(body), position, []}

      match?({:block, _, _, _, _, _}, hit) ->
        done = block_effects(body, hit, context)
        sound = {:sound, d.sound, "neutral", position, 1.0, hit_pitch()}
        # `onHitBlock` also ends a Piercing arrow's piercing.
        data = %{
          d
          | shake: @shake,
            crit: false,
            sound: default_sound(type),
            life: 0,
            pierce: 0,
            pierced: []
        }

        {:keep, Projectile.impulse(%{body | data: data}), position, done ++ [sound]}

      match?({:entities, [_ | _]}, hit) ->
        {:entities, [{id, at} | _]} = hit

        case targets[id] do
          nil -> {:keep, tail(body), at, []}
          target when type == @trident -> trident_hit(body, at, target, context)
          target -> arrow_hit(body, at, Map.put(target, :id, id), context)
        end

      true ->
        {:keep, body, position, []}
    end
  end

  ## Firework rockets

  # `FireworkRocketEntity.tick` after its move: a hit explodes it (a block's
  # only with bursts), its first tick's launch sound (volume 3), and past
  # its lifetime it explodes.
  defp planned(%Body{type: @rocket, data: d} = body, _old, position, hit, _, _targets, _context) do
    launch =
      if d.life == 0,
        do: [{:sound, "minecraft:entity.firework_rocket.launch", "ambient", position, 3.0, 1.0}],
        else: []

    life = d.life + 1
    body = %{body | data: %{d | life: life}}

    hit_explodes =
      case hit do
        {:entity, _, _} -> true
        {:block, _, _, _, _, _} -> FireworkRocket.explosions(d.item) != []
        _ -> false
      end

    if hit_explodes or life > d.lifetime,
      do: {:remove, launch ++ [{:event, 17, position}, {:rocket_blast, body, position}]},
      else: {:keep, body, position, launch}
  end

  ## Thrown items

  defp planned(%Body{type: type} = body, old, position, hit, _loosened, targets, context)
       when type in ~w(minecraft:snowball minecraft:ice_ball minecraft:egg minecraft:ender_pearl
                       minecraft:splash_potion minecraft:lingering_potion
                       minecraft:experience_bottle) do
    case hit do
      nil ->
        {:keep, body, position, []}

      {:block, at, face, _, _, _} when type == "minecraft:experience_bottle" ->
        bottle(at, relative({0, 0, 0}, face))

      {:entity, _id, at} when type == "minecraft:experience_bottle" ->
        {vx, vy, vz} = body.velocity
        bottle(at, {-vx, -vy, -vz})

      {:entity, id, at}
      when type not in ["minecraft:splash_potion", "minecraft:lingering_potion"] ->
        case targets[id] do
          nil ->
            thrown(body, old, at, context)

          target ->
            damage = ball_damage(body, target)
            hit = body |> projectile_hit(context.me, at, :thrown, damage) |> ball(body)
            {:hurt, target, hit, fn _ -> thrown(body, old, at, context) end}
        end

      {:entity, _id, at} ->
        thrown(body, old, at, context)

      {:block, at, face, cell, _, _} ->
        body |> thrown(old, at, context) |> douse(body, face, cell)
    end
  end

  ## Shulker bullets

  # Peaceful takes it (`checkDespawn`); what it hits takes 4 and floats up,
  # a block stops it with a sound; otherwise it turns where it must.
  defp planned(%Body{type: @bullet} = body, _old, position, hit, _, targets, context) do
    cond do
      context[:difficulty] == :peaceful ->
        {:remove, []}

      true ->
        case hit do
          nil ->
            target = bullet_target(body, context[:targets] || [])
            {:keep, ShulkerBullet.turn(body, position, target, context.read), position, []}

          {:entity, id, at} ->
            case targets[id] do
              nil ->
                {:remove, []}

              target ->
                hit = projectile_hit(body, context.me, at, :mob_projectile, 4.0)

                {:hurt, target, hit,
                 fn
                   true -> {:remove, [{:effects, target, [@levitation], hit}]}
                   false -> {:remove, []}
                 end}
            end

          {:block, _, _, _, _, _} ->
            {:remove, ShulkerBullet.feedback(:block, position)}
        end
    end
  end

  ## Llama spit

  # `LlamaSpit`: its kernel step says with `loosened` that it is gone.
  defp planned(%Body{type: @spit} = body, _old, position, hit, gone, targets, context) do
    left = if gone, do: {:remove, []}, else: {:keep, body, position, []}

    case hit do
      nil ->
        left

      {:entity, id, at} ->
        case targets[id] do
          nil ->
            left

          target ->
            {:hurt, target, projectile_hit(body, context.me, at, :spit, 1.0), fn _ -> left end}
        end

      {:block, _, _, _, _, _} ->
        {:remove, []}
    end
  end

  ## Fireballs

  defp planned(
         %Body{type: "minecraft:small_fireball"} = body,
         _old,
         position,
         hit,
         _,
         targets,
         context
       ) do
    case hit do
      nil ->
        {:keep, body, position, []}

      {:entity, id, at} ->
        case targets[id] do
          nil ->
            {:remove, []}

          target ->
            hit =
              body
              |> projectile_hit(context.me, at, fireball_source(body), 5.0)
              |> Map.put(:ignite, 100)

            {:hurt, target, hit, fn _ -> {:remove, []} end}
        end

      {:block, _at, face, cell, _, _} ->
        fires = context.mob_griefing or not mob_owned?(body)
        {:remove, if(fires, do: [{:fire, relative(cell, face)}], else: [])}
    end
  end

  defp planned(%Body{type: @fireball} = body, _old, position, hit, _, targets, context) do
    explode = &fireball_blast(body, &1, context)

    case hit do
      nil ->
        {:keep, body, position, []}

      {:entity, id, at} ->
        case targets[id] do
          nil ->
            explode.(at)

          target ->
            hit = projectile_hit(body, context.me, at, fireball_source(body), 6.0)
            {:hurt, target, hit, fn _ -> explode.(at) end}
        end

      {:block, at, _, _, _, _} ->
        explode.(at)
    end
  end

  defp planned(
         %Body{type: "minecraft:dragon_fireball"} = body,
         _old,
         position,
         hit,
         _,
         _,
         _
       ) do
    case hit do
      nil ->
        {:keep, body, position, []}

      {:entity, _, at} ->
        breath(body, at)

      {:block, _, _, _, _, _} ->
        breath(body, position)
    end
  end

  ## Wither skulls

  defp planned(%Body{type: @skull} = body, _old, position, hit, _, targets, context) do
    explode = fn at -> {:remove, [{:explode, skull_blast(body, at, context)}]} end

    case hit do
      nil ->
        {:keep, body, position, []}

      {:entity, id, at} ->
        case targets[id] do
          nil ->
            explode.(at)

          target ->
            {:hurt, target, skull_hit(body, at, context), fn _ -> explode.(at) end}
        end

      {:block, at, _, _, _, _} ->
        explode.(at)
    end
  end

  ## Wind charges

  defp planned(%Body{type: type} = body, _old, position, hit, _, targets, context)
       when type in @charges do
    case hit do
      nil ->
        {:keep, body, position, []}

      {:entity, id, at} ->
        case targets[id] do
          nil ->
            burst(body, at)

          target ->
            hit = projectile_hit(body, context.me, at, :wind_charge, 1.0)
            {:hurt, target, Map.put(hit, :post_attack, true), fn _ -> burst(body, at) end}
        end

      {:block, {x, y, z}, face, _, _, _} ->
        {dx, dy, dz} = relative({0, 0, 0}, face)
        burst(body, {x + dx * 0.25, y + dy * 0.25, z + dz * 0.25})
    end
  end

  ## Eyes of ender

  defp planned(%Body{type: @eye} = body, _old, {x, y, z} = position, _hit, _, _, _) do
    life = body.data.life + 1

    if life > 80 do
      sound = {:sound, "minecraft:entity.ender_eye.death", "neutral", position, 1.0, 1.0}

      gone =
        if body.data.survive,
          do: {:spawn, item_record(body.data.item, position)},
          else: {:level_event, {floor(x), floor(y), floor(z)}, 2003, 0}

      {:remove, [sound, gone]}
    else
      {:keep, %{body | data: %{body.data | life: life}}, position, []}
    end
  end

  ## Arrow hits

  # `AbstractArrow.onHitEntity` on one entity (an arrow does not pierce).
  # `AbstractArrow.onHitEntity`: its damage (the weapon's enchantments on
  # its base, VMC-037q: Power) by its speed, a Piercing arrow's count of what
  # it passed, the critical bonus; then on a hurt the weapon's Punch, the
  # post-attack effects, the tipped effect and the sound, and a Piercing
  # arrow flies on.
  defp arrow_hit(body, at, target, context) do
    d = body.data
    pierce = Map.get(d, :pierce, 0)

    if pierce > 0 and length(d.pierced) >= pierce + 1 do
      {:remove, []}
    else
      arrow_hurt(body, at, target, context, pierce)
    end
  end

  defp arrow_hurt(body, at, target, context, pierce) do
    d = body.data
    {vx, vy, vz} = body.velocity
    speed = Float32.round(:math.sqrt(vx * vx + vy * vy + vz * vz))
    {base, knockback} = enchanted(d, target, body.type, at)
    damage = min(ceil(speed * base), 2_147_483_647)
    body = if pierce > 0, do: %{body | data: %{d | pierced: [target.id | d.pierced]}}, else: body

    damage =
      if d.crit,
        do: min(damage + :rand.uniform(div(damage, 2) + 2) - 1, 2_147_483_647),
        else: damage

    hit = projectile_hit(body, context.me, at, :arrow, damage * 1.0)

    # What it hits burns, and a TNT minecart goes off by its speed.
    hit =
      if Projectile.burning?(body),
        do: Map.merge(hit, %{ignite: 100, burning_arrow: body.velocity}),
        else: hit

    # `Arrow.doPostHurtEffects`: a tipped arrow's effects (VMC-034o), a
    # stray's slowness (VMC-043b), a spectral arrow's Glowing.
    effects = Projectile.effects(body)
    hit = if effects != [], do: Map.put(hit, :effects, effects), else: hit
    hit = if knockback > 0.0, do: Map.put(hit, :punch, {knockback, {vx, vz}}), else: hit

    # One that does not pierce stays in a player.
    hit = if pierce == 0, do: Map.put(hit, :lodges, :arrow), else: hit

    # The weapon's and the target's post-attack effects (the weapon in the
    # attacker's hand).
    hit =
      if d.weapon,
        do:
          %{hit | attacker: %{hit.attacker | mainhand: d.weapon}} |> Map.put(:post_attack, true),
        else: Map.put(hit, :post_attack, true)

    {:hurt, target, hit,
     fn
       true ->
         sound = {:sound, d.sound, "neutral", at, 1.0, hit_pitch()}

         # The shooter hears a hit on another player.
         bell =
           case {target, d.owner} do
             {%{ref: {:player, uuid}}, %{player: true, uuid: owner}} when owner != uuid ->
               [{:player, owner, :arrow_hit_player}]

             _ ->
               []
           end

         if pierce > 0,
           do: {:keep, tail(body), at, [sound | bell]},
           else: {:remove, [sound | bell]}

       false ->
         # `ProjectileDeflection.REVERSE` at a fifth of the power, then the
         # tick's drag and gravity.
         {x, y, z} = body.velocity
         turn = Float32.round(170.0 + float() * 20.0)

         body = %{
           body
           | velocity: {x * -0.1, y * -0.1, z * -0.1},
             yaw: Float32.round(body.yaw + turn)
         }

         {bx, by, bz} = body.velocity

         if bx * bx + by * by + bz * bz < 1.0e-7 do
           drop = if d.pickup == :allowed, do: [{:spawn, item_record(d.item, at, 0.1)}], else: []
           {:remove, drop}
         else
           {:keep, Projectile.impulse(tail(body)), at, []}
         end
     end}
  end

  # The arrow's base damage and knockback after its weapon's enchantments
  # (`EnchantmentHelper.modifyDamage`, `modifyKnockback` on 0): Power, Punch.
  defp enchanted(%{weapon: nil} = d, _target, _type, _at), do: {d.damage, 0.0}

  defp enchanted(d, target, type, at) do
    levels = Enchant.levels(d.weapon)

    owner =
      case d.owner do
        %{type: owner_type} when is_binary(owner_type) -> owner_type
        %{player: true} -> "minecraft:player"
        _ -> nil
      end

    # (Where the owner is by now is not known here: it counts as where its arrow hit.)
    view = fn type, uuid ->
      Enchant.entity(type_id: EntityTypes.id(type), who: Enchant.known(type, at, uuid: uuid))
    end

    ctx = %{
      this: view.(target.type, target[:uuid]),
      attacker: owner && view.(owner, d.owner[:uuid]),
      direct: view.(type, nil),
      damage:
        {Valimc.Protocol.DamageTypes.id(if type == @trident, do: :trident, else: :arrow), false}
    }

    {Enchant.value(:damage, levels, ctx, d.damage), Enchant.value(:knockback, levels, ctx, 0.0)}
  end

  defp default_sound(@trident), do: "minecraft:item.trident.hit_ground"
  defp default_sound(_type), do: "minecraft:entity.arrow.hit"

  # `ThrownTrident.onHitEntity`: eight damage (`trident`) and it has dealt
  # it; hurt or not, its hit sound and it bounces back
  # (`ProjectileDeflection.REVERSE` at (0.02, 0.2, 0.02)), then the rest of
  # its tick.
  defp trident_hit(body, at, target, context) do
    d = body.data
    # Its item is its weapon (`getWeaponItem`): Impaling (VMC-037q).
    {damage, _knockback} = enchanted(%{d | weapon: d.item}, target, body.type, at)

    hit =
      body
      |> projectile_hit(context.me, at, :trident, damage)
      |> then(&%{&1 | attacker: %{&1.attacker | mainhand: d.item}})
      |> Map.put(:post_attack, true)

    body = %{body | data: %{d | dealt: true}}

    {:hurt, target, hit,
     fn _hurt ->
       sound = {:sound, "minecraft:item.trident.hit", "neutral", at, 1.0, 1.0}
       {x, y, z} = body.velocity
       turn = Float32.round(170.0 + float() * 20.0)

       body = %{
         body
         | velocity: {x * -0.01, y * -0.1, z * -0.01},
           yaw: Float32.round(body.yaw + turn)
       }

       {:keep, Projectile.impulse(tail(body)), at, [sound]}
     end}
  end

  # What the enchantments of its weapon, or a trident's own, do where it hits a block
  # (`EnchantmentHelper.onHitBlock`): Channeling's lightning on a rod.
  defp block_effects(%Body{type: type, data: d} = body, {_, at, _, cell, _, _}, context) do
    with [_ | _] = levels <- Enchant.levels(if(type == @trident, do: d.item, else: d.weapon)),
         block when block != nil <- context.read.(cell),
         ctx = %{
           this: Projectile.view(body, at),
           block_state: block,
           thundering: Map.get(context, :thundering, false),
           block: {Valimc.Data.Blocks.block_id(block), context.sees_sky.(cell)}
         },
         [_ | _] = actions <- Enchant.entity_hook(:hit_block, levels, ctx) do
      [{:enchanted, actions, clamped(at, cell)}]
    else
      _ -> []
    end
  end

  # `BlockPos.clampLocationWithin`: a point in the cell, off its far faces.
  defp clamped({x, y, z}, {cx, cy, cz}) do
    edge = Float32.round(1.0e-5)
    within = fn v, c -> v |> max(c + edge) |> min(c + 1.0 - edge) end
    {within.(x, cx), within.(y, cy), within.(z, cz)}
  end

  # The rest of an arrow's tick after its entity hit: drag (none in water)
  # and gravity.
  defp tail(%Body{velocity: {x, y, z}, data: d} = body) do
    drag = if d.in_water, do: 1.0, else: Float32.round(0.99)
    gravity = if body.no_gravity or d.in_ground, do: 0.0, else: 0.05
    %{body | velocity: {x * drag, y * drag - gravity, z * drag}}
  end

  # `1.2 / (random.nextFloat() * 0.2 + 0.9)`.
  defp hit_pitch, do: Float32.round(1.2 / Float32.round(Float32.round(float() * 0.2) + 0.9))

  ## Thrown hits

  @doc """
  What a thrown item's hit does (`ThrowableBallProjectile.getDamage`): a snowball hurts a blaze,
  an ice ball anything by its speed.
  """
  def ball_damage(%{type: "minecraft:snowball"}, %{type: "minecraft:blaze"}), do: 3.0

  def ball_damage(%{type: "minecraft:ice_ball", velocity: {x, y, z}}, _target) do
    speed = Float32.round(:math.sqrt(x * x + y * y + z * z))
    ceil(min(Float32.round(speed * Float32.round(1.3)), 2_147_483_647.0)) * 1.0
  end

  def ball_damage(_body, _target), do: 0.0

  # A ball is its own weapon (`getWeaponItem`): one that hurt brings what its enchantments do
  # after an attack, and one of `#knocks_back_players_even_with_zero_damage` pushes a player.
  defp ball(hit, %Body{type: type} = body) when type in @balls do
    stack = Projectile.stack(body)
    hit = if pushes?(stack), do: Map.put(hit, :pushes, true), else: hit

    cond do
      hit.amount == 0.0 -> hit
      body.data.owner == nil -> Map.put(hit, :post_attack, true)
      true -> hit |> put_in([:attacker, :mainhand], stack) |> Map.put(:post_attack, true)
    end
  end

  defp ball(hit, _body), do: hit

  defp pushes?(nil), do: false

  defp pushes?(%ItemStack{item_id: id}), do: id in pushing()

  tagged(pushing(tags), do: ids(tags, "item", "knocks_back_players_even_with_zero_damage"))

  defp thrown(%Body{type: "minecraft:snowball"}, _old, at, _context),
    do: {:remove, [{:event, 3, at}]}

  defp thrown(%Body{type: "minecraft:ice_ball"}, _old, at, _context) do
    pitch = Float32.round(0.4 / Float32.round(Float32.round(float() * 0.4) + 0.8))

    {:remove,
     [{:event, 3, at}, {:sound, "minecraft:entity.ice_ball.break", "neutral", at, 0.5, pitch}]}
  end

  defp thrown(%Body{type: "minecraft:egg"} = body, _old, at, _context) do
    count =
      cond do
        :rand.uniform(8) != 1 -> 0
        :rand.uniform(32) == 1 -> 4
        true -> 1
      end

    chicks = for _ <- 1..count//1, do: {:spawn, chick(body, at)}
    {:remove, [{:event, 3, at} | chicks]}
  end

  defp thrown(%Body{type: "minecraft:ender_pearl"} = body, old, _at, _context) do
    case body.data.owner do
      %{player: true, uuid: uuid} ->
        landing = %{
          dimension: Valimc.World.Dimension.current(),
          position: old,
          cooldown: body.portal_cooldown > 0
        }

        {:remove, [{:player, uuid, {:ender_pearl, landing}}]}

      _ ->
        {:remove, []}
    end
  end

  defp thrown(%Body{type: "minecraft:splash_potion"} = body, _old, at, _context),
    do: {:remove, soak(body, at) ++ [{:splash, body, at}]}

  # `ThrownLingeringPotion.onHitAsPotion`: a cloud of its potion where it
  # broke (a potion without effects leaves none), at the potion's duration
  # scale, and the splash's level event.
  defp thrown(%Body{type: "minecraft:lingering_potion"} = body, _old, {x, y, z} = at, _context) do
    stack = Projectile.stack(body)
    contents = potion_contents(stack)
    effects = Valimc.Protocol.PotionContents.effects(contents)
    events = broken(contents, {floor(x), floor(y), floor(z)})

    if effects == [] do
      {:remove, soak(body, at) ++ events}
    else
      cloud =
        Valimc.Entity.EffectCloud.lingering(body.data.owner, contents, duration_scale(stack))

      {:remove, [{:cloud, Store.body_record(cloud, :crypto.strong_rand_bytes(16), at)} | events]}
    end
  end

  # The potions whose bottle does something to those around it.
  tagged soaks(tags) do
    [hurts, douses, wets] =
      for tag <- ~w(hurts_water_sensitive_entities extinguishes_entities rehydrates_axolotls),
          do: ids(tags, "potion", tag)

    %{hurts: hurts, douses: douses, wets: wets, any: Enum.uniq(hurts ++ douses ++ wets)}
  end

  # What water does to those around it (`affectEntitiesAround`, VMC-097i).
  defp soak(body, at) do
    if potion_contents(Projectile.stack(body)).potion in soaks().any,
      do: [{:soak, body, at}],
      else: []
  end

  # A potion's drops and its glass, others for one that works at once.
  defp broken(%{potion: potion} = contents, cell) do
    instant =
      potion != nil and
        Enum.any?(Valimc.Data.PotionTypes.effects(potion), fn {id, _} -> id in instant_ids() end)

    {drops, glass} = if instant, do: {2007, 1054}, else: {2002, 1053}
    [{:level_event, cell, drops, potion_color(contents)}, {:level_event, cell, glass, 0}]
  end

  # `ThrownExperienceBottle.onHit` (VMC-091): its splash, its break and 3 to
  # 11 experience off the face it hit, or back from the entity.
  defp bottle({x, y, z} = at, direction) do
    cell = {floor(x), floor(y), floor(z)}
    points = 1 + :rand.uniform(5) + :rand.uniform(5)
    orbs = Valimc.Entity.ExperienceOrbs.orbs(at, [points], direction)

    {:remove,
     [{:level_event, cell, 2002, @bottle_color}, {:level_event, cell, 1053, 0}] ++
       Enum.map(orbs, &{:spawn, &1})}
  end

  # `ThrownEgg.onHit`: a chick (age -24000) at the egg, facing its way.
  defp chick(body, {x, y, z}) do
    {:ok, chicken} = Body.new("minecraft:chicken")
    chicken = %{chicken | yaw: body.yaw, head_yaw: body.yaw, data: %{chicken.data | age: -24_000}}
    Store.body_record(chicken, :crypto.strong_rand_bytes(16), {x, y, z})
  end

  ## Fireball hits

  # `AbstractWindCharge.explode`.
  defp burst(%Body{type: type, data: %{owner: owner}} = body, at) do
    burst = Valimc.World.Explosion.wind_charge(type, at, owner)
    {:remove, [{:explode, %{burst | silent: Body.silent?(body)}}]}
  end

  # `damageSources().fireball(this, owner)`: unattributed without an owner.
  defp fireball_source(%Body{data: %{owner: nil}}), do: :unattributed_fireball
  defp fireball_source(_body), do: :fireball

  # `WitherSkull.onHitEntity`: the wither's hit, or without one 5 of magic;
  # Wither II for 10 seconds on normal, 40 on hard.
  defp skull_hit(body, at, context) do
    {source, amount} = if body.data.owner, do: {:wither_skull, 8.0}, else: {:magic, 5.0}
    hit = projectile_hit(body, context.me, at, source, amount)

    hit =
      if body.data.owner,
        do: Map.merge(hit, %{post_attack: true, feeds: {body.data.owner.uuid, 5.0}}),
        else: hit

    case context.difficulty do
      :normal -> Map.put(hit, :effects, [withering(200)])
      :hard -> Map.put(hit, :effects, [withering(800)])
      _ -> hit
    end
  end

  defp withering(ticks),
    do: {Valimc.Data.EffectTypes.id("wither"), {ticks, 1, false, true, true}}

  # `WitherSkull.onHit`: `level.explode(this, 1.0F, false, MOB)`, caused by
  # who fired it.
  defp skull_blast(body, at, context) do
    hit = projectile_hit(body, context.me, at, :wither_skull, 0.0)

    %Valimc.World.Explosion{
      center: at,
      radius: 1.0,
      decay: Valimc.World.GameRules.get(:mob_explosion_drop_decay),
      blocks: context.mob_griefing,
      interacts: context.mob_griefing,
      soft: body.data.dangerous,
      frees_bees: true,
      silent: Body.silent?(body)
    }
    |> Valimc.World.Explosion.caused_by(body.data.owner && hit.attacker)
  end

  # `AbstractThrownPotion.onHitBlock`, before its splash: a potion that
  # douses fire (`#douses_fire`, water) puts out what burns on the face it
  # hit, the block it hit and the four beside that face (VMC-032c6d).
  defp douse({:remove, effects}, %Body{type: type} = body, face, cell)
       when type in ["minecraft:splash_potion", "minecraft:lingering_potion"] do
    if Valimc.Blocks.Campfire.douses_fire?(potion_contents(Projectile.stack(body)).potion) do
      effect = relative(cell, face)
      # `Direction.Plane.HORIZONTAL`: north, east, south, west.
      cells = [effect, cell | for(f <- [2, 5, 3, 4], do: relative(effect, f))]
      {:remove, [{:douse, cells} | effects]}
    else
      {:remove, effects}
    end
  end

  defp douse(outcome, _body, _face, _cell), do: outcome

  # `BlockPos.relative(direction)`, in `Direction` order.
  defp relative({x, y, z}, face) do
    {dx, dy, dz} =
      elem({{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}}, face)

    {x + dx, y + dy, z + dz}
  end

  defp mob_owned?(%Body{data: %{owner: %{player: false}}}), do: true
  defp mob_owned?(_body), do: false

  # `DragonFireball.onHit`: a dragon's breath cloud and level event 2006.
  defp breath(body, {x, y, z} = at) do
    cloud = Valimc.Entity.EffectCloud.dragon_breath(body.data.owner)
    record = Store.body_record(cloud, :crypto.strong_rand_bytes(16), at)
    {:remove, [{:cloud, record}, {:level_event, {floor(x), floor(y), floor(z)}, 2006, 1}]}
  end

  ## Hits

  @doc """
  The hit of `body` (the direct entity `me`) at `at` dealing `amount` of damage type `type`: the
  projectile is the direct entity, its owner (or itself) the attacker, and
  knockback follows its motion (`calculateHorizontalHurtKnockbackDirection`).
  """
  def projectile_hit(%Body{} = body, me, at, type, amount) do
    {vx, _, vz} = body.velocity

    attacker =
      case body.data.owner do
        nil ->
          me

        owner ->
          Projectile.attacker(owner)
      end

    %{
      source: DamageSource.new(type),
      amount: amount,
      attacker: attacker,
      direct: me,
      position: at,
      direction: {-vx, -vz},
      projectile: true
    }
  end

  @doc "`ItemEntity` of `stack` at `position` (`spawnAtLocation`, `offset` up)."
  def item_record(%ItemStack{} = stack, {x, y, z}, offset \\ 0.0) do
    [vx, vz] = for _ <- 1..2, do: :rand.uniform_real() * 0.2 - 0.1

    %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x,
      y: y + offset,
      z: z,
      stack: stack,
      motion: %Valimc.Entity.ItemMotionState{velocity: {vx, 0.2, vz}, pickup_delay: 10}
    }
  end

  @doc """
  `AbstractThrownPotion.onHit`'s splash: for each living target near
  `location` (`%{ref, box, type}`), the effects it receives: `{target,
  actions}` with actions `{:add, id, [rung]}`, `{:heal, amount}` or
  `{:hurt, :indirect_magic, amount}` scaled by distance, and the level
  events of the splash.
  """
  def splash(%Body{} = body, {lx, ly, lz}, targets, age) do
    stack = Projectile.stack(body)
    contents = potion_contents(stack)
    effects = Valimc.Protocol.PotionContents.effects(contents)
    %{width: w, height: h} = EntityTypes.fetch(body.type)
    half = w / 2
    potion = {lx - half, ly, lz - half, lx + half, ly + h, lz + half}
    margin = ((age - 2) / 20) |> max(0.0) |> min(0.3)

    hits =
      for target <- targets,
          dist = box_distance_sq(potion, inflate(target.box, margin)),
          box_intersects?(target.box, inflate3(potion, 4.0, 2.0, 4.0)),
          dist < 16.0 do
        scale = 1.0 - :math.sqrt(dist) / 4.0
        {target, Enum.flat_map(effects, &splash_effect(&1, scale, target.type))}
      end

    events = broken(contents, {floor(lx), floor(ly), floor(lz)})
    {Enum.reject(hits, fn {_, actions} -> actions == [] end), events}
  end

  @doc """
  What a water bottle that broke at `location` does to the living `targets`
  around it (`affectEntitiesAround`): `[{target, actions}]`, `:douse` for all
  within four blocks (`#extinguishes_entities`), `{:hurt, :indirect_magic,
  1.0}` for those water hurts (`#hurts_water_sensitive_entities`), and
  `:rehydrate` for an axolotl anywhere in the box (`#rehydrates_axolotls`).
  """
  def soak(%Body{} = body, {lx, ly, lz}, targets) do
    %{width: w, height: h} = EntityTypes.fetch(body.type)
    potion = potion_contents(Projectile.stack(body)).potion
    %{hurts: hurts, douses: douses, wets: wets} = soaks()
    half = w / 2
    around = inflate3({lx - half, ly, lz - half, lx + half, ly + h, lz + half}, 4.0, 2.0, 4.0)

    for %{type: type, position: {x, y, z}} = target <- targets,
        box_intersects?(target.box, around) do
      near = (x - lx) * (x - lx) + (y - ly) * (y - ly) + (z - lz) * (z - lz) < 16.0
      hurt = near and potion in hurts and Valimc.Data.HostileFacts.water_sensitive?(type)

      {target,
       if(hurt, do: [{:hurt, :indirect_magic, 1.0}], else: []) ++
         if(near and potion in douses, do: [:douse], else: []) ++
         if(type == "minecraft:axolotl" and potion in wets, do: [:rehydrate], else: [])}
    end
  end

  defp instant_ids,
    do: Enum.map(~w(instant_health instant_damage), &Valimc.Data.EffectTypes.id/1)

  defp splash_effect({id, [{ticks, amp, ambient, particles, icon} | _]}, scale, type) do
    heal = Valimc.Data.EffectTypes.id("instant_health")
    harm = Valimc.Data.EffectTypes.id("instant_damage")
    inverted = type != "minecraft:player" and EntityTypes.tag?(type, "inverted_healing_and_harm")

    cond do
      id in [heal, harm] ->
        heals = id == heal != inverted

        if heals,
          do: [{:heal, trunc(scale * Bitwise.bsl(4, amp) + 0.5) * 1.0}],
          else: [{:hurt, :indirect_magic, trunc(scale * Bitwise.bsl(6, amp) + 0.5) * 1.0}]

      true ->
        duration = trunc(scale * ticks + 0.5)
        # `endsWithin(20)` drops the shortest.
        if duration >= 20 or ticks == -1,
          do: [
            {:add, id, [{if(ticks == -1, do: -1, else: duration), amp, ambient, particles, icon}]}
          ],
          else: []
    end
  end

  defp duration_scale(stack), do: Valimc.Protocol.PotionContents.duration_scale(stack)
  defp potion_contents(stack), do: Valimc.Protocol.PotionContents.of(stack)

  # `PotionContents.getColor`.
  defp potion_color(contents), do: Valimc.Protocol.PotionContents.color(contents)

  defp box_distance_sq({ax0, ay0, az0, ax1, ay1, az1}, {bx0, by0, bz0, bx1, by1, bz1}) do
    dx = max(max(ax0 - bx1, bx0 - ax1), 0.0)
    dy = max(max(ay0 - by1, by0 - ay1), 0.0)
    dz = max(max(az0 - bz1, bz0 - az1), 0.0)
    dx * dx + dy * dy + dz * dz
  end

  defp inflate(box, d), do: inflate3(box, d, d, d)

  defp inflate3({x0, y0, z0, x1, y1, z1}, dx, dy, dz),
    do: {x0 - dx, y0 - dy, z0 - dz, x1 + dx, y1 + dy, z1 + dz}

  defp box_intersects?({ax0, ay0, az0, ax1, ay1, az1}, {bx0, by0, bz0, bx1, by1, bz1}),
    do: ax0 < bx1 and ax1 > bx0 and ay0 < by1 and ay1 > by0 and az0 < bz1 and az1 > bz0
end
