defmodule Valimc.Player.Spear do
  @moduledoc """
  A player's spear (VMC-037q), run in the group hosting the player, with
  the pure rules in `Valimc.Living.Spear`:

  - the jab (the `stab` player action, `PiercingWeapon.attack`): every body
    along the look within the spear's reach takes a stab
    (`Player.stabAttack`, the strength-scaled damage and the jab's
    knockback), the attack strength starts over, Lunge runs, and the
    spear's sounds and stab swing play. An attack packet does nothing while
    a spear is in the main hand (`handleAttack`).
  - the charge (`KineticWeapon.damageEntities`, each tick the spear is
    raised): past the spear's delay, every body along the look not stabbed
    in its contact cooldown takes a stab whose damage grows with the speed
    toward it, as far as the charge's damage, knockback and dismount
    conditions hold.
  - Lunge (`postPiercingAttack`, also after a melee attack): the enchanted
    item's `post_piercing_attack` effects, its push along the look, food
    exhaustion, wear and sound.

  A stab goes through the one hurt path for bodies (`Region.hurt_entity/3`
  with a `stab`) or to the stabbed player's session, whose answer goes on
  here (`landed/3`, VMC-037r). Bodies in another group are not hit (as with
  melee). A mob's speed is its published velocity, not vanilla's
  position change a tick. A rider the jab or charge dismounts gets off what it
  rides (VMC-060b1), and nobody stabs what rides with them.
  """
  alias Valimc.Admin.Protection
  alias Valimc.Data.{EntityTypes, Float32, Grid}
  alias Valimc.Living.{DamageSource, Enchant, Interaction, Melee, Weapons}
  alias Valimc.Living.Spear, as: Rules
  alias Valimc.Menus.Inventory
  alias Valimc.Physics.Clip
  alias Valimc.Player.{Attack, Input, Kinetics, Movement, Use, Vitals}
  alias Valimc.Protocol.{CombatPackets, EnchantmentEffects, EntityPackets}
  alias Valimc.World
  alias Valimc.World.Region
  import Valimc.Protocol.Codec, only: [send_packets: 2]
  import Bitwise, only: [&&&: 2]

  @player EntityTypes.id("minecraft:player")
  # `EntityEvent` of a charge that met a body: the client plays its hit sound.
  @kinetic_hit 2

  @doc "`STAB` (`handlePlayerAction`): the main hand's jab."
  def jab(state) do
    mainhand = Inventory.held(state.inventory, :main)
    piercing = Weapons.piercing(mainhand)
    ticker = state.attack.ticker
    speed = Attack.attack_speed(state, mainhand)

    cond do
      state.life_stage != :alive or state.player.game_mode.current == :spectator or
        not Input.loaded?(state.player.input) or
          Melee.too_weak?(Weapons.minimum_charge(mainhand), ticker, speed, 5) ->
        state

      piercing == nil ->
        state

      true ->
        damage = Attack.attack_damage(mainhand, state.player.living)
        strength = Melee.strength(ticker, speed)

        {state, hit} =
          state
          |> targets(mainhand)
          |> Enum.reduce({state, false}, fn {view, owner}, {state, hit} ->
            {state, affected} =
              stab(state, :main, view, owner, damage, strength, false, %{
                damage: true,
                knockback: piercing.knockback,
                dismount: piercing.dismounts
              })

            {state, hit or affected}
          end)

        state = lunge(%{state | attack: %{state.attack | ticker: 0}})

        state =
          if hit and piercing.hit_sound, do: Attack.sound(state, piercing.hit_sound), else: state

        state
        |> others(piercing.sound)
        |> swing(mainhand)
    end
  end

  @doc """
  `Item.use` of a kinetic weapon (`kinetic_weapon`): the spear is raised in
  `hand`, its stab memory starts over, and others hear it.
  """
  def raise(state, hand, stack) do
    kinetic = Weapons.kinetic(stack)
    state = %{state | active_use: Use.drawing(stack, hand, :spear), attack: forget(state.attack)}

    state =
      Valimc.Player.ItemUse.publish_item_use(state, Use.start_flags(state.player.use_flags, hand))

    others(state, kinetic.sound)
  end

  defp forget(%Attack{} = attack), do: %{attack | stabbed: %{}}
  defp forget(attack), do: attack

  @doc "One tick of a raised spear's charge (`KineticWeapon.damageEntities`)."
  def charge(%{life_stage: :alive, active_use: %Use{kind: :spear} = use} = state) do
    stack = Inventory.held(state.inventory, use.hand)
    kinetic = Weapons.kinetic(stack)
    used = if kinetic, do: Use.elapsed(use) - kinetic.delay, else: -1

    # Past every condition's time nothing more can happen; the search stops.
    if used < 0 or used > horizon(kinetic) or stack.item_id != use.item_id do
      state
    else
      player = state.player
      look = Clip.view_vector(player.pitch, player.yaw)
      known = player.motion.known_movement
      # The memory starts over with each use, so the use's ticks time it.
      now = Use.elapsed(use)
      base = Weapons.player_base("minecraft:attack_damage")

      {state, affected} =
        state
        |> targets(stack)
        |> Enum.reduce({state, false}, fn {view, owner}, {state, affected} ->
          stabbed = state.attack.stabbed

          case stabbed[view.uuid] do
            at when is_integer(at) and now - at < kinetic.contact_cooldown ->
              {state, affected}

            _ ->
              state = %{
                state
                | attack: %{state.attack | stabbed: Map.put(stabbed, view.uuid, now)}
              }

              {attacker, relative} = Rules.speeds(look, known, view.velocity)
              holds = Rules.conditions(kinetic, used, attacker, relative)

              if holds.damage or holds.knockback or holds.dismount do
                damage = Rules.charge_damage(base, kinetic, relative)

                {state, hit} = stab(state, use.hand, view, owner, damage, 1.0, true, holds)

                {state, affected or hit}
              else
                {state, affected}
              end
          end
        end)

      if affected, do: contact(state), else: state
    end
  end

  def charge(state), do: state

  defp horizon(kinetic) do
    [kinetic.dismount, kinetic.knockback, kinetic.damage]
    |> Enum.map(&((&1 && &1.ticks) || -1))
    |> Enum.max()
  end

  @doc """
  Lunge and the other `post_piercing_attack` effects of the main hand's
  enchantments (`EnchantmentHelper.doPostPiercingAttackEffects`).
  """
  def lunge(state) do
    case Inventory.held(state.inventory, :main) do
      nil ->
        state

      stack ->
        case Attack.enchantments(stack) do
          levels when map_size(levels) == 0 ->
            state

          levels ->
            :post_piercing_attack
            |> Enchant.entity_hook(Enum.sort(levels), %{this: view(state)}, :mainhand)
            |> Enum.reduce(state, &lunge_action(&2, &1))
        end
    end
  end

  # Lunge's requirements read the player: no vehicle, not gliding, not in
  # water, and in creative or fed above 6.
  defp view(state) do
    player = state.player

    Enchant.entity(
      type_id: @player,
      on_ground: player.motion.on_ground,
      fall_distance: player.motion.fall_distance * 1.0,
      fall_flying: (player.input.shared_flags &&& 0x80) != 0,
      in_water: in_water?(player),
      player: {Atom.to_string(player.game_mode.current), player.food.level}
    )
  end

  defp in_water?(player) do
    case Valimc.Player.PoseQuery.run(player) do
      {:ok, %{kinetics: kinetics}} -> Map.get(kinetics, :water, false)
      _ -> false
    end
  end

  # `ApplyEntityImpulse`: along the look, sent to the player alone.
  defp lunge_action(%{player: player} = state, {:impulse, direction, scale, magnitude}) do
    {dx, dy, dz} = Rules.impulse(direction, scale, magnitude, player.pitch, player.yaw)
    {x, y, z} = Kinetics.velocity(player)
    velocity = {x + dx, y + dy, z + dz}

    if Map.has_key?(player, :motion) and Kinetics.admissible?(player, velocity) do
      player = %{player | motion: %{player.motion | velocity: velocity}}
      state = %{state | player: Valimc.Player.Impulse.extend(player, 10)}
      send_packets(state, [EntityPackets.motion(player.entity_id, velocity)])
      state
    else
      state
    end
  end

  defp lunge_action(state, {:exhaustion, amount}),
    do: Vitals.apply_effect_action(state, {:exhaust, amount})

  defp lunge_action(state, {:item_damage, n}), do: Attack.wear(state, :main, n)

  defp lunge_action(state, {:sound, name, volume, pitch}) do
    %{x: x, y: y, z: z} = state.player
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    Attack.broadcast(state, CombatPackets.sound(name, "player", {x, y, z}, volume, pitch, seed))
  end

  defp lunge_action(state, _action), do: state

  # `Player.stabAttack` on one body with the item in `hand`: `{state,
  # affected}`. `base` is the damage before the enchantments; `using`
  # whether it is a charge's (no strength scaling), `holds` what it does
  # (`%{damage, knockback, dismount}`).
  defp stab(state, hand, view, owner, base, strength, using, holds) do
    %{damage: dealt, knockback: knocks} = holds
    weapon = Inventory.held(state.inventory, hand)
    player = state.player
    levels = Attack.enchantments(weapon)
    target = EntityTypes.id(view.type)
    enchanted = EnchantmentEffects.damage(levels, target, @player, Float32.round(base))
    {amount, magic} = Rules.stab(Float32.round(base), enchanted, strength, using, dealt)

    knockback =
      Float32.round(
        EnchantmentEffects.knockback(
          levels,
          target,
          @player,
          Float32.round(Attack.attribute(weapon, "minecraft:attack_knockback", player.living))
        ) / 2.0
      )

    me = Attack.attacker(state, weapon)
    motion = player.motion

    blow = %{stab: hand, using: using, view: view, weapon: weapon, magic: magic, knocks: knocks}

    request = %{
      source: DamageSource.new(Weapons.damage_type(weapon, :player_attack)),
      amount: amount,
      attacker: me,
      direct: me,
      position: {player.x, player.y, player.z},
      extra_knockback: {knockback, Melee.facing(player.yaw)},
      post_attack: true,
      stab: {dealt, knocks},
      attacker_motion: {motion.fall_distance * 1.0, motion.on_ground, player.abilities.flying}
    }

    if view.kind == :player do
      # Its session answers (`landed/3`), so the jab's or charge's sound is
      # the answer's too.
      request = if holds.dismount, do: Map.put(request, :dismounts, true), else: request
      {Attack.hurt(state, blow, request), false}
    else
      with {:ok, outcome} <- Region.hurt_entity(owner, view.uuid, request),
           thrown = holds.dismount and Region.ride(owner, view.uuid, :get_off) == :ok,
           true <- outcome.hurt or knocks or thrown do
        {stabbed(state, blow, outcome), true}
      else
        _ -> {state, false}
      end
    end
  end

  @doc "What a stab on another player did (`Valimc.Player.Attack.landed/3`)."
  def landed(state, %{knocks: knocks} = blow, %{hurt: hurt, thrown: thrown} = outcome)
      when hurt or knocks or thrown do
    state = stabbed(state, blow, outcome)

    if blow.using,
      do: contact(state),
      else: Attack.sound(state, Weapons.piercing(blow.weapon).hit_sound)
  end

  def landed(state, _blow, _outcome), do: state

  # A charge met a body; how many it met since it was raised counts.
  defp contact(state) do
    met = %{count: map_size(state.attack.stabbed)}
    Valimc.Player.Advancements.trigger(state.player.uuid, :spear_mobs, met)
    Attack.broadcast(state, EntityPackets.entity_event(state.player.entity_id, @kinetic_hit))
  end

  defp stabbed(state, %{view: view} = blow, %{hurt: hurt} = outcome) do
    actual = if hurt, do: Float32.round(outcome.previous - outcome.health), else: 0.0
    Attack.dealt(state, blow.weapon, view, actual)
    state = if hurt, do: Valimc.Player.Enchantments.attacked(state, outcome, view), else: state
    state = Valimc.Player.Fights.dealt(state, view)

    state =
      if blow.magic > 0.0,
        do: Attack.broadcast(state, EntityPackets.animate(view.entity_id, :magic_critical_hit)),
        else: state

    state = if actual > 2.0, do: indicate(state, view, trunc(actual * 0.5)), else: state

    state =
      case Weapons.weapon(blow.weapon) do
        %{wear: wear} -> Attack.wear(state, blow.stab, wear)
        nil -> state
      end

    Vitals.apply_effect_action(state, {:exhaust, 0.1})
  end

  defp indicate(state, %{at: {x, y, z}} = view, count) do
    Attack.broadcast(
      state,
      CombatPackets.particles(
        "minecraft:damage_indicator",
        {x, y + Attack.height(view) * 0.5, z},
        {0.1, 0.0, 0.1},
        0.2,
        count
      )
    )
  end

  # `ProjectileUtil.getHitEntitiesAlong` with `PiercingWeapon.canHitEntity`:
  # living bodies this group owns along the look within reach, the blocks'
  # collision shapes stopping it.
  defp targets(state, weapon) do
    player = state.player
    mode = player.game_mode.current

    {_min, _max, margin} =
      reach = Rules.reach(Weapons.attack_range(weapon), mode, Interaction.entity_range(player))

    eye = Interaction.eye(player)
    look = Clip.view_vector(player.pitch, player.yaw)
    {from, to} = Rules.segment(eye, look, player.motion.known_movement, reach)
    read = reader(player.dimension)
    hit = Clip.clip(eye, to, :none, read.(eye, to), :collider)
    to = if hit.miss, do: to, else: hit.location

    if not hit.miss and distance_squared(eye, to) < distance_squared(eye, from) do
      []
    else
      views = Map.new(nearby(player), fn {id, view} -> {id, Attack.as_body(view)} end)

      bodies =
        for {id, view} <- views,
            pierced?(view, player) and not together?(id, player),
            do: {id, Attack.box(view)}

      clip = fn a, b ->
        case Clip.clip(a, b, :none, read.(a, b), :collider) do
          %{miss: true} -> nil
          %{location: location} -> location
        end
      end

      for id <- Rules.hits(from, to, margin, bodies, clip),
          view = views[id],
          not kept?(view, player),
          {:ok, owner} <- [Attack.owner_of(player.dimension, view)],
          do: {view, owner}
    end
  end

  # `ArmorStand.skipAttackInteraction`: one where the player may change nothing.
  defp kept?(%{type: "minecraft:armor_stand", at: {x, y, z}}, player),
    do: not Protection.may_interact?(player.uuid, {floor(x), floor(y), floor(z)})

  defp kept?(_view, _player), do: false

  # `PiercingWeapon.canHitEntity`.
  defp pierced?(%{kind: :mob, type: type} = view, _player),
    do: EntityTypes.living?(type) and not Map.get(view, :dying, false)

  defp pierced?(%{kind: :player} = view, player),
    do:
      view.alive and not view.spectator and view.entity_id != player.entity_id and
        Valimc.World.Scoreboard.Allies.harmable?(player.uuid, view.uuid)

  defp pierced?(_view, _player), do: false

  # `isPassengerOfSameVehicle`.
  defp together?(id, %{vehicle: %{id: vehicle, passengers: riders}}),
    do: id == vehicle or id in riders

  defp together?(_id, _player), do: false

  defp nearby(%{x: x, z: z, dimension: dimension}) do
    {cx, cz} = Grid.chunk_key(x, z)
    chunks = for dx <- -1..1, dz <- -1..1, do: {cx + dx, cz + dz}
    sections = MapSet.new(chunks, &Grid.section(dimension, &1))
    {views, _} = World.visible_entities(sections, chunks)
    views
  end

  # The block states along a ray, read from their owners (unloaded or
  # unowned cells read as air).
  defp reader(dimension) do
    fn from, to ->
      states =
        from
        |> Clip.cells(to)
        |> Enum.group_by(fn {x, _, z} -> Grid.region_key(Grid.chunk_key(x, z)) end)
        |> Enum.flat_map(fn {key, positions} ->
          # A query reads at most 128 cells.
          for batch <- Enum.chunk_every(positions, 128), do: {key, batch}
        end)
        |> Enum.reduce(%{}, fn {key, positions}, acc ->
          with {:ok, owner} <- World.existing_owner(Grid.section(dimension, key, :section)),
               {:ok, %{blocks: blocks}} <- Region.observe_blocks(owner, positions) do
            Map.merge(acc, blocks)
          else
            _ -> acc
          end
        end)

      &states[&1]
    end
  end

  # `swingAndResetAttackStrength` without the swinging player: the weapon's
  # attack animation to the others.
  defp swing(state, weapon) do
    Movement.broadcast_player_packet(state, Valimc.Player.Swing.attack(state, weapon))
    state
  end

  # A sound at the player from the players' source.
  defp sound(state, name) do
    %{x: x, y: y, z: z} = state.player
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    CombatPackets.sound(name, "player", {x, y, z}, 1.0, 1.0, seed)
  end

  # `playSound(causer, ...)`: everyone around but the causer.
  defp others(state, name) do
    Movement.broadcast_player_packet(state, sound(state, name))
    state
  end

  defp distance_squared({ax, ay, az}, {bx, by, bz}),
    do: (ax - bx) * (ax - bx) + (ay - by) * (ay - by) + (az - bz) * (az - bz)
end
