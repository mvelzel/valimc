defmodule Valimc.Player.Attack do
  @moduledoc """
  A player's melee (VMC-037n), run in the group hosting the player:

  - the attack strength ticker (`Player.tick`): it counts ticks and starts
    over when the main hand's item changes, and on a swing (`punch`,
    `handlePunch`, which also shows the swing to others);
  - an attack (`handleAttack`, then `Player.attack`) on a body in reach that
    this group owns: the strength-scaled damage with the weapon's enchantment
    bonus, criticals, sprint knockback, the sweep around a sword's target,
    the weapon's wear, food exhaustion, and vanilla's sounds, critical hit
    animations and damage indicator particles. The hit goes through the one
    hurt path for bodies (`Region.hurt_entity/3`).

  A hit and each sweep run the enchantments' post-attack effects in the
  hurt mob (VMC-037q: Fire Aspect, Bane of Arthropods' slowness, the mob's
  Thorns, whose hurt comes back here). An attack ends with the main hand's
  `post_piercing_attack` effects (Lunge). With a spear in the main hand the
  attack packet does nothing: the spear jabs instead (`Valimc.Player.Spear`,
  which shares the helpers marked `@doc false` here).

  Another player is attacked the same way (VMC-037r), but its own session
  takes the hit and answers with what it did (`hurt/3`, `landed/3`).

  Not attacked yet: bodies in another group (only while two groups merge).
  Effects on attack damage and speed
  (Strength, Weakness, Haste, Mining Fatigue) are VMC-037's.
  """
  alias Valimc.Admin.Protection
  alias Valimc.Data.{EffectTypes, EntityTypes, Float32, Grid}

  alias Valimc.Living.{
    Attributes,
    DamageSource,
    Durability,
    Enchant,
    Melee,
    OwnAttributes,
    Weapons
  }

  alias Valimc.Menus.Inventory
  alias Valimc.Player.{CreativeInventory, Input, Movement, Statistics, Vitals}
  alias Valimc.Player.Advancements.Events
  alias Valimc.Protocol.{CombatPackets, EnchantmentEffects, EntityPackets, ItemStack, Wire}
  alias Valimc.World
  alias Valimc.World.Region
  alias Valimc.World.Scoreboard.Allies
  import Valimc.Protocol.Codec, only: [send_packets: 2, reject: 2]
  import Bitwise, only: [&&&: 2]

  # `stabbed`: a raised spear's bodies by uuid, at the use's tick of their
  # last contact (`recentKineticEnemies`, VMC-037q).
  defstruct ticker: 0, mainhand: nil, stabbed: %{}

  @doc "Publish the player's attack-speed attribute only when its derived modifiers change."
  def publish_speed(%{phase: :play} = state) do
    mainhand = Inventory.held(state.inventory, :main)
    %{effects: effects, attributes: own} = state.player.living
    {:ok, derived} = Attributes.attack_speed(mainhand, effects, own)

    if derived.attribute == Map.get(state, :attack_speed_view) do
      state
    else
      send_packets(state, [
        Valimc.Protocol.Packets.attribute(state.player.entity_id, derived.attribute)
      ])

      Map.put(state, :attack_speed_view, derived.attribute)
    end
  end

  def publish_speed(state), do: state

  @player EntityTypes.id("minecraft:player")
  @mace Valimc.Protocol.ItemTypes.id("minecraft:mace")
  @blindness Valimc.Data.EffectTypes.id("blindness")
  @placed ["minecraft:leash_knot", "minecraft:armor_stand"]
  @attached Valimc.Entity.Attached.types()
  # `EntityEvent` of a main-hand item breaking.

  @doc "One player tick of the attack strength ticker (`Player.tick`)."
  def tick(%{attack: %__MODULE__{} = attack} = state) do
    current = Inventory.held(state.inventory, :main)
    ticker = attack.ticker + 1
    ticker = if item(attack.mainhand) != item(current), do: 0, else: ticker
    %{state | attack: %{attack | ticker: ticker, mainhand: current}}
  end

  def tick(state), do: state

  defp item(nil), do: nil
  defp item(%ItemStack{item_id: id}), do: id

  @doc "`punch` (`handlePunch`): the main-hand swing, shown to others; strength starts over."
  def punch(%{attack: %__MODULE__{} = attack} = state) do
    weapon = Inventory.held(state.inventory, :main)
    Movement.broadcast_player_packet(state, Valimc.Player.Swing.attack(state, weapon))
    %{state | attack: %{attack | ticker: 0}}
  end

  def punch(state), do: state

  @doc "`attack` (`handleAttack`): the entity of network id in the payload."
  def attack(state, payload) do
    {id, <<>>} = Wire.take_varint(payload)

    cond do
      state.life_stage != :alive or state.player.game_mode.current == :spectator or
          not Input.loaded?(state.player.input) ->
        state

      # A spear jabs instead (`handleAttack`, VMC-037q: `Valimc.Player.Spear`).
      Weapons.piercing(Inventory.held(state.inventory, :main)) != nil ->
        state

      true ->
        case aimed(state, id) do
          {:redirected, view, owner} ->
            deflect(state, view, owner)

          # A fence knot breaks and an armour stand is struck, where the player may
          # change them (`skipAttackInteraction`: no attack follows).
          {:ok, %{type: type, at: {x, y, z}} = view, owner} when type in @placed ->
            cond do
              not Protection.may_interact?(state.player.uuid, {floor(x), floor(y), floor(z)}) ->
                state

              type == "minecraft:leash_knot" ->
                Region.hurt_entity(owner, view.uuid, brush(state))
                state

              true ->
                strike(state, view, owner)
            end

          # No attack of one on a painting, a frame or a cushion (`BlockAttachedEntity`).
          {:ok, %{type: type} = view, owner} when type in @attached ->
            Region.hurt_entity(owner, view.uuid, brush(state))
            state

          # An interaction notes who (`Interaction.skipAttackInteraction`,
          # VMC-051c3); one that responds is struck too, and not hurt.
          {:ok, %{type: "minecraft:interaction"} = view, owner} ->
            me = attacker(state, Inventory.held(state.inventory, :main))
            hit = %{source: DamageSource.new(:generic), amount: 1.0, attacker: me}

            case Region.touch_entity(owner, view.uuid, :attack, state.player.uuid) do
              {:ok, response} ->
                Events.struck(hit, %{hurt: true})
                if response, do: strike(state, view, owner), else: state

              _ ->
                state
            end

          {:ok, view, owner} ->
            strike(state, view, owner)

          :invalid ->
            reject(
              state,
              Valimc.Text.translatable("multiplayer.disconnect.invalid_entity_attacked")
            )

          :none ->
            state
        end
    end
  end

  @doc """
  The body of network id `id` in reach and owned by this group:
  `{:ok, view, owner}`, `:invalid` for an item, an orb or the player itself
  (vanilla disconnects an attack on them), else `:none`.
  """
  def target(state, id) do
    %{dimension: dimension} = player = state.player
    views = around(player)

    with %{} = view <- views[id] || dragon_part(views, id) || :none,
         true <- in_reach?(player, view) || :none,
         true <- (view.kind not in [:item, :orb] and id != player.entity_id) || :invalid,
         true <- hittable?(view) || :none,
         {:ok, owner} <- owner_of(dimension, view) do
      {:ok, as_body(view), owner}
    else
      {:error, _} -> :none
      other -> other
    end
  end

  @doc "The section, of this group, that has the body `id` near the player."
  def owner(state, id), do: with({:ok, _view, owner} <- near(state, id), do: {:ok, owner})

  @doc "`owner/2` with the body's view: `{:ok, view, owner}` or `:none`."
  def near(%{player: player}, id) do
    with %{^id => view} <- around(player),
         {:ok, owner} <- owner_of(player.dimension, view) do
      {:ok, view, owner}
    else
      _ -> :none
    end
  end

  defp around(%{x: x, z: z, dimension: dimension}) do
    {cx, cz} = Grid.chunk_key(x, z)
    chunks = for dx <- -1..1, dz <- -1..1, do: {cx + dx, cz + dz}
    {views, _} = World.visible_entities(MapSet.new(chunks, &Grid.section(dimension, &1)), chunks)
    views
  end

  # A spectator is not there to hit (`isAttackable`).
  defp hittable?(%{kind: :player, spectator: spectator}), do: not spectator
  defp hittable?(_view), do: true

  @doc "A published player's view with a body's type and its pose's box; others as they are."
  def as_body(%{kind: :player, at: at, pose: pose} = view) do
    {:ok, %{box: box}} = Valimc.Living.PlayerBody.geometry(view, pose, at)
    Map.merge(view, %{type: "minecraft:player", box: box})
  end

  def as_body(view), do: view

  # Dragon parts are created by the client from the root's consecutive ids;
  # only their one authoritative living body is published and stored.
  defp dragon_part(views, id) do
    Enum.find_value(0..7, fn part ->
      case views[id - part - 1] do
        %{type: "minecraft:ender_dragon", dragon_parts: parts} = view ->
          {x0, y0, z0, x1, _, z1} = box = elem(parts, part)

          Map.merge(view, %{
            entity_id: id,
            at: {(x0 + x1) / 2, y0, (z0 + z1) / 2},
            dragon_part: part,
            part_box: box
          })

        _ ->
          nil
      end
    end)
  end

  # `isWithinAttackRange(item, box, 3.0)`: the eye within the entity
  # interaction range of the box, plus the buffer.
  defp in_reach?(player, view) do
    {ex, ey, ez} = Valimc.Living.Interaction.eye(player)
    {x0, y0, z0, x1, y1, z1} = box(view)
    dx = max(max(x0 - ex, ex - x1), 0.0)
    dy = max(max(y0 - ey, ey - y1), 0.0)
    dz = max(max(z0 - ez, ez - z1), 0.0)
    range = Valimc.Living.Interaction.entity_range(player) + 3.0
    :math.sqrt(dx * dx + dy * dy + dz * dz) <= range
  end

  # A fence knot's entity stands at its block's corner, its box at the
  # block's centre (VMC-043c3).
  @doc false
  def box(%{part_box: box}), do: box

  def box(%{at: {x, y, z}, type: "minecraft:leash_knot"}),
    do: {x + 0.3125, y + 0.375, z + 0.3125, x + 0.6875, y + 0.875, z + 0.6875}

  def box(%{box: box}), do: box

  def box(%{at: {x, y, z}} = view) do
    type =
      Map.get(view, :type) ||
        if(view.kind == :item, do: "minecraft:item", else: "minecraft:experience_orb")

    case EntityTypes.fetch(type) do
      %{width: w, height: h} -> {x - w / 2, y, z - w / 2, x + w / 2, y + h, z + w / 2}
      nil -> {x, y, z, x, y, z}
    end
  end

  @doc false
  def owner_of(dimension, view) do
    case World.existing_owner(Grid.section(dimension, Grid.region_key(view.chunk), :section)) do
      {:ok, {pid, _} = owner} when pid == self() -> {:ok, owner}
      _ -> {:error, :not_local}
    end
  end

  # A projectile that an attack turns back (VMC-037o) is no other target.
  defp aimed(state, id) do
    with {:ok, view, owner} = found <- target(state, id),
         do:
           if(Valimc.Entity.Projectile.redirectable?(view.type),
             do: {:redirected, view, owner},
             else: found
           )
  end

  # `Player.deflectProjectile` (VMC-037o): the projectile flies along the
  # player's look at its original speed, now the player's, and the attack
  # strength starts over.
  defp deflect(state, view, owner) do
    player = state.player
    me = %{uuid: player.uuid, id: player.entity_id, player: true}
    look = Valimc.Player.Projectiles.look(player)

    case Region.deflect_projectile(owner, view.uuid, look, me) do
      :ok ->
        sound(
          %{state | attack: %{state.attack | ticker: 0}},
          "minecraft:entity.player.attack.nodamage"
        )

      _ ->
        state
    end
  end

  # `Player.attack` on a body.
  defp strike(state, view, owner) do
    mainhand = Inventory.held(state.inventory, :main)
    ticker = state.attack.ticker
    speed = attack_speed(state, mainhand)

    if Melee.too_weak?(Weapons.minimum_charge(mainhand), ticker, speed, 5) do
      state
    else
      state
      |> do_strike(view, owner, mainhand, Melee.strength(ticker, speed))
      |> Valimc.Player.Spear.lunge()
    end
  end

  defp do_strike(state, view, owner, mainhand, strength) do
    player = state.player
    effects = player.living.effects
    enchantments = enchantments(mainhand)
    target = EntityTypes.id(view.type)
    damage = attack_damage(mainhand, player.living)
    sprinting = Attributes.sprinting?(player.input.shared_flags)
    motion = player.motion
    {:ok, movement} = Attributes.movement_speed(effects, sprinting, player.living.attributes)
    smash = smash?(state, mainhand)

    case Melee.attack(%{
           bonus: if(smash, do: smash_bonus(state, mainhand, view), else: 0.0),
           damage: damage,
           enchanted:
             EnchantmentEffects.damage(enchantments, target, @player, Float32.round(damage)),
           strength: strength,
           sprinting: sprinting,
           critical:
             motion.fall_distance > 0 and not motion.on_ground and
               not Map.has_key?(effects, @blindness) and EntityTypes.living?(view.type) and
               not Map.has_key?(view, :dragon_part) and not sprinting,
           sweep:
             motion.on_ground and
               Melee.slow_enough?(motion.known_movement, Float32.round(movement.value)) and
               Weapons.sword?(mainhand)
         }) do
      :none ->
        state

      {:ok, hit} ->
        me = attacker(state, mainhand)

        source =
          DamageSource.new(
            if(smash, do: :mace_smash, else: Weapons.damage_type(mainhand, :player_attack))
          )

        knockback =
          Float32.round(
            Float32.round(
              EnchantmentEffects.knockback(
                enchantments,
                target,
                @player,
                Float32.round(attribute(mainhand, "minecraft:attack_knockback", player.living))
              ) / 2.0
            ) + if(hit.sprint_knockback, do: 0.5, else: 0.0)
          )

        facing = Melee.facing(player.yaw)

        request = %{
          source: source,
          amount: hit.damage,
          attacker: me,
          direct: me,
          position: {player.x, player.y, player.z},
          extra_knockback: {knockback, facing},
          post_attack: true,
          attacker_motion: {motion.fall_distance * 1.0, motion.on_ground, player.abilities.flying}
        }

        request =
          if Map.has_key?(view, :dragon_part),
            # Native extra knockback pushes the non-living part alone; its
            # velocity never moves the root. The hurt path's base push remains.
            do:
              Map.merge(request, %{dragon_part: view.dragon_part, extra_knockback: {0.0, facing}}),
            else: request

        state =
          if hit.sprint_knockback,
            do: sound(state, "minecraft:entity.player.attack.knockback"),
            else: state

        blow = %{
          hit: hit,
          view: view,
          owner: owner,
          me: me,
          source: source,
          enchantments: enchantments,
          strength: strength,
          facing: facing,
          smash: smash,
          mainhand: mainhand
        }

        hurt(state, blow, request)
    end
  end

  @doc """
  Hurt the body or player of `blow.view` with `request`; what follows is
  `landed/3`. A body's owner answers here. A player's own session takes the
  hit after this callback, and its answer continues the attack
  (`Valimc.Player.Hurt.struck/2`, VMC-037r).
  """
  def hurt(state, %{view: %{kind: :player, uuid: uuid}} = blow, request) do
    send(self(), {:player, uuid, {:hurt, Map.put(request, :blow, blow)}})
    state
  end

  def hurt(state, %{view: view, owner: owner} = blow, request) do
    case Region.hurt_entity(owner, view.uuid, request) do
      {:ok, outcome} -> landed(state, blow, outcome)
      _ -> landed(state, blow, %{hurt: false})
    end
  end

  @doc "What follows a hit (`Player.attack` after `hurtOrSimulate`), by the `outcome` it had."
  def landed(state, %{stab: _} = blow, outcome),
    do: Valimc.Player.Spear.landed(state, blow, outcome)

  def landed(state, %{hit: hit, view: view} = blow, %{hurt: true} = outcome) do
    actual =
      if Map.has_key?(view, :dragon_part),
        do: 0.0,
        else: Float32.round(outcome.previous - outcome.health)

    dealt(state, blow.mainhand, view, actual)

    state
    |> smashed(blow.smash, view, blow.owner)
    |> Valimc.Player.Enchantments.attacked(outcome, view)
    |> sweep(hit, view, blow.me, blow.source, blow.enchantments, blow.strength, blow.facing)
    |> show(effects(hit, true, actual), view)
    |> Valimc.Player.Fights.dealt(view)
    |> wear(blow.mainhand)
    |> Vitals.apply_effect_action({:exhaust, 0.1})
  end

  def landed(state, blow, _outcome), do: show(state, effects(blow.hit, false, 0.0), blow.view)

  # `MaceItem.canSmashAttack`: a mace swung after falling more than 1.5
  # blocks, not gliding (VMC-037q).
  defp smash?(state, %ItemStack{item_id: id}) do
    id == @mace and state.player.motion.fall_distance > 1.5 and
      (state.player.input.shared_flags &&& 0x80) == 0
  end

  defp smash?(_state, _mainhand), do: false

  # `MaceItem.getAttackDamageBonus`: 4 a block for the first 3, 2 for the
  # next 5, 1 after, and the mace's `smash_damage_per_fallen_block` effects
  # (Density) for every block.
  defp smash_bonus(state, mainhand, view) do
    fall = state.player.motion.fall_distance

    damage =
      cond do
        fall <= 3.0 -> 4.0 * fall
        fall <= 8.0 -> 12.0 + 2.0 * (fall - 3.0)
        true -> 22.0 + fall - 8.0
      end

    ctx = %{
      this: Enchant.entity(type_id: EntityTypes.id(view.type)),
      attacker: Valimc.Player.Enchantments.view(state),
      direct: Valimc.Player.Enchantments.view(state),
      damage: {Valimc.Protocol.DamageTypes.id(:mace_smash), true}
    }

    per_block = Enchant.value(:smash_damage_per_fallen_block, Enchant.levels(mainhand), ctx, 0.0)
    Float32.round(damage + per_block * fall)
  end

  # `MaceItem.hurtEnemy` and `postHurtEnemy` after a smash: the player stops
  # falling (barely rising, no fall damage from it), the smash sounds, and
  # the bodies around the target are knocked back (`knockback`: its dust
  # where it stands, and the pushes, which the target's owner runs once this
  # callback ends, `Valimc.World.Smash`).
  defp smashed(state, false, _view, _owner), do: state

  defp smashed(state, true, view, {pid, epoch}) do
    {x, y, z} = view.at

    smash = %Valimc.World.Smash{
      center: view.at,
      box: box(view),
      attacker: state.player.uuid,
      target: view.uuid,
      heavy: state.player.motion.fall_distance > 5.0
    }

    send(pid, {:resource, epoch, {:smash, smash}})
    # `getOnPos`: the cell just under its feet.
    on = {floor(x), floor(y - 1.0e-5), floor(z)}

    state
    |> stop_smash(view)
    |> broadcast(Valimc.Protocol.Packets.level_event(2013, on, 750))
  end

  defp stop_smash(state, view) do
    player = state.player
    {vx, _, vz} = player.motion.velocity
    heavy = player.motion.fall_distance > 5.0
    motion = %{player.motion | velocity: {vx, 0.01, vz}, fall_distance: 0.0}
    player = Valimc.Player.Impulse.smashed(%{player | motion: motion})
    grounded = Map.get(view, :on_ground, false)
    player = if grounded, do: Valimc.Player.Dust.smash(player), else: player
    state = %{state | player: player}
    Movement.send_velocity(state, motion.velocity)

    sound =
      cond do
        not grounded -> "minecraft:item.mace.smash_air"
        heavy -> "minecraft:item.mace.smash_ground_heavy"
        true -> "minecraft:item.mace.smash_ground"
      end

    sound(state, sound)
  end

  # `doSweepAttack`: the living bodies around the target, within 3 blocks of
  # the player, each but its teammates hurt and knocked back.
  defp sweep(state, %{sweep: false}, _view, _me, _source, _enchantments, _strength, _facing),
    do: state

  defp sweep(state, hit, view, me, source, enchantments, strength, facing) do
    state = sound(state, "minecraft:entity.player.attack.sweep")
    player = state.player

    name = "minecraft:sweeping_damage_ratio"

    enchanted =
      for {^name, id, amount, op} <-
            EnchantmentEffects.attribute_modifiers([{:mainhand, enchantments}]),
          do: {id, amount, op}

    own = player.living.attributes
    {base, modifiers} = OwnAttributes.merge(own, name, Weapons.player_base(name), enchanted)
    ratio = Attributes.value(name, base, modifiers)
    base = Melee.sweep_damage(ratio, hit.base)
    {x0, y0, z0, x1, y1, z1} = box(view)
    reach = {x0 - 1.0, y0 - 0.25, z0 - 1.0, x1 + 1.0, y1 + 0.25, z1 + 1.0}
    %{x: x, z: z, dimension: dimension} = player
    {cx, cz} = Grid.chunk_key(x, z)
    chunks = for dx <- -1..1, dz <- -1..1, do: {cx + dx, cz + dz}
    {views, _} = World.visible_entities(MapSet.new(chunks, &Grid.section(dimension, &1)), chunks)

    for {_, nearby} <- views,
        swept?(nearby, player),
        nearby.uuid != view.uuid,
        not Allies.allied?(player.uuid, nearby.uuid, nearby[:body]),
        nearby = as_body(nearby),
        Valimc.Data.Box.intersects?(reach, box(nearby)),
        distance_squared(player, nearby.at) < 9.0,
        {:ok, owner} <- [owner_of(dimension, nearby)] do
      amount =
        Float32.round(
          EnchantmentEffects.damage(enchantments, EntityTypes.id(nearby.type), @player, base) *
            strength
        )

      request = %{
        source: source,
        amount: amount,
        attacker: me,
        direct: me,
        position: {player.x, player.y, player.z},
        extra_knockback: {Melee.default_knockback(), facing},
        post_attack: true,
        sweep: true
      }

      if nearby.kind == :player,
        do: send(self(), {:player, nearby.uuid, {:hurt, request}}),
        else: Region.hurt_entity(owner, nearby.uuid, request)
    end

    {dx, dz} = {-elem(facing, 0), -elem(facing, 1)}
    # `getY(0.5)`: half the player's height as it stands.
    {:ok, size} = Valimc.Living.PlayerBody.dimensions(player)
    y = player.y + size["height"] * 0.5

    broadcast(
      state,
      CombatPackets.particles(
        "minecraft:sweep_attack",
        {player.x + dx, y, player.z + dz},
        {dx, 0.0, dz},
        0.0,
        0
      )
    )
  end

  # Living, and another than the player.
  defp swept?(%{kind: :mob} = view, _player), do: Map.get(view, :alive, false)

  defp swept?(%{kind: :player} = view, player),
    do: view.alive and not view.spectator and view.entity_id != player.entity_id

  defp swept?(_view, _player), do: false

  @doc """
  What an attack shows after its hit lands (`attackVisualEffects` and
  `damageStatsAndHearts`) or not (`hurt` false): `[{:sound, name} |
  {:animate, action} | {:particles, name, count}]` in vanilla's order, for
  an attack `hit` (`Melee.attack/1`) that took `actual` health. The sprint
  knockback sound before the hit and the sweep's sound and particles are the
  sweep's.
  """
  def effects(_hit, false, _actual), do: [{:sound, "minecraft:entity.player.attack.nodamage"}]

  def effects(hit, true, actual) do
    sound =
      cond do
        hit.critical ->
          [{:sound, "minecraft:entity.player.attack.crit"}, {:animate, :critical_hit}]

        hit.sweep ->
          []

        hit.full ->
          [{:sound, "minecraft:entity.player.attack.strong"}]

        true ->
          [{:sound, "minecraft:entity.player.attack.weak"}]
      end

    magic = if hit.magic > 0.0, do: [{:animate, :magic_critical_hit}], else: []

    indicator =
      if actual > 2.0,
        do: [{:particles, "minecraft:damage_indicator", trunc(actual * 0.5)}],
        else: []

    sound ++ magic ++ indicator
  end

  @doc "How high a body in view is, a young one less than its type."
  def height(view) do
    {_, bottom, _, _, top, _} = box(view)
    top - bottom
  end

  defp show(state, effects, %{at: {x, y, z}} = view) do
    Enum.reduce(effects, state, fn
      {:sound, name}, acc ->
        sound(acc, name)

      {:animate, action}, acc ->
        broadcast(acc, EntityPackets.animate(view.entity_id, action))

      {:particles, name, count}, acc ->
        at = {x, y + height(view) * 0.5, z}
        broadcast(acc, CombatPackets.particles(name, at, {0.1, 0.0, 0.1}, 0.2, count))
    end)
  end

  # `hurtEnemy` and `postHurtEnemy`: a weapon wears by its wear per attack.
  @doc false
  # `ItemStack.hurtEnemy` and `damageStatsAndHearts`: a weapon that struck a
  # living body was used, and the damage it did counts.
  def dealt(%{player: %{uuid: uuid}}, weapon, view, damage) do
    if EntityTypes.living?(view.type) do
      if Weapons.weapon(weapon), do: Statistics.award(uuid, {:used, weapon.item_id})

      if not Map.has_key?(view, :dragon_part),
        do: Statistics.points(uuid, :damage_dealt, damage)
    end

    :ok
  end

  defp wear(state, mainhand) do
    case Weapons.weapon(mainhand) do
      nil -> state
      %{wear: wear} -> wear(state, :main, wear)
    end
  end

  @doc false
  # `hurtAndBreak` of the item in `hand` by `cost`, its break shown.
  def wear(state, hand, cost) do
    case Inventory.held(state.inventory, hand) do
      nil ->
        state

      stack ->
        creative = state.player.game_mode.current == :creative
        {after_weapon, broken} = Durability.hurt_and_break(stack, cost, creative)
        state = Valimc.Player.ItemUse.broke(state, broken, hand)
        slot = if hand == :main, do: 36 + state.inventory.selected, else: 45

        slots =
          if after_weapon,
            do: Map.put(state.inventory.slots, slot, after_weapon),
            else: Map.delete(state.inventory.slots, slot)

        inventory = %{state.inventory | slots: slots} |> Inventory.advance()
        CreativeInventory.resync_inventory(%{state | inventory: inventory})
    end
  end

  # `playServerSideSound`: at the player, from the players' source.
  @doc false
  def sound(state, name) do
    %{x: x, y: y, z: z} = state.player
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    broadcast(state, CombatPackets.sound(name, "player", {x, y, z}, 1.0, 1.0, seed))
  end

  # To the player and the players around it.
  @doc false
  def broadcast(state, packet) do
    Movement.broadcast_player_packet(state, packet)
    send_packets(state, [packet])
    state
  end

  # A player's hit on what only breaks (`BlockAttachedEntity`).
  defp brush(state) do
    me = attacker(state, Inventory.held(state.inventory, :main))
    %{source: DamageSource.new(:player_attack), amount: 0.0, attacker: me}
  end

  @doc false
  def attacker(state, mainhand),
    do: %{
      uuid: state.player.uuid,
      entity_id: state.player.entity_id,
      player: true,
      name: state.player.name,
      creative: state.player.game_mode.current == :creative,
      may_build: state.player.game_mode.current in [:survival, :creative],
      type: "minecraft:player",
      mainhand: mainhand,
      luck: Attributes.luck(state.player.living.effects, state.player.living.attributes),
      # Where it looks, which a sulfur cube flies by (VMC-043m6).
      aim: aim(state.player)
    }

  defp aim(%{x: x, y: y, z: z} = player) do
    {ex, ey, ez} = Valimc.Living.Interaction.eye(player)

    {{ex * 1.0, ey * 1.0, ez * 1.0}, {player.yaw * 1.0, player.pitch * 1.0},
     {x * 1.0, y * 1.0, z * 1.0}}
  end

  @doc false
  def attack_speed(state, mainhand) do
    %{effects: effects, attributes: own} = state.player.living
    {:ok, derived} = Attributes.attack_speed(mainhand, effects, own)
    derived.value
  end

  @doc """
  The player's `minecraft:attack_damage` with `mainhand` held: the
  weapon's modifiers, then Strength's and Weakness's
  (`MobEffect.createModifiers`), then the player's own.
  """
  def attack_damage(mainhand, living),
    do: attribute(mainhand, "minecraft:attack_damage", living)

  @doc false
  def attribute(mainhand, name, living) do
    modifiers =
      for {^name, id, amount, op} <- Weapons.modifiers(mainhand, :mainhand),
          do: {id, amount, op}

    from_effects =
      for {effect, [{_, amplifier, _, _, _} | _]} <- Enum.sort(living.effects),
          {^name, id, amount, op} <-
            Valimc.Data.HostileFacts.effect_modifiers(EffectTypes.name(effect), amplifier),
          do: {id, amount, op}

    {base, modifiers} =
      OwnAttributes.merge(
        living.attributes,
        name,
        Weapons.player_base(name),
        modifiers ++ from_effects
      )

    Attributes.value(name, base, modifiers)
  end

  @doc false
  def enchantments(nil), do: %{}

  def enchantments(%ItemStack{components: components}),
    do: Map.get(components, "minecraft:enchantments", %{})

  defp distance_squared(%{x: x, y: y, z: z}, {ox, oy, oz}),
    do: (x - ox) * (x - ox) + (y - oy) * (y - oy) + (z - oz) * (z - oz)
end
