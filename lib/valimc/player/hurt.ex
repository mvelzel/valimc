defmodule Valimc.Player.Hurt do
  @moduledoc """
  A hit an entity deals a player (VMC-037n): `Player.hurtServer` and
  `LivingEntity.hurtServer` for a mob's melee (`Entity.Combat`'s hit shape),
  run in the player's session. `plan/2` is the pure part: the difficulty
  scales a living non-player's hit; a raised shield blocks its share of a hit
  from in front (`BlocksAttacks`, after the block delay) and wears; a partly
  blocked melee hit knocks the blocker back. `hurt/2` then takes the rest
  through the hurt window, armor and absorption (`Vitals.apply_damage/5`),
  knocks the player away from the source unless fully blocked, adds the
  attacker's extra knockback, and plays the shield's block sound and the
  player's hurt or death sound. Knockback reaches the client as its velocity.

  An attack's enchantment effects follow (`Player.Enchantments.struck/3`,
  VMC-037q: Thorns, a weapon's Fire Aspect).

  An axe's or a warden's blocked hit disables the shield (VMC-037r). A falling
  block's hit wears the helmet, which takes a quarter of it (VMC-097d), and
  the camera tilts from the side of a hit no shield met (VMC-097a).
  """
  alias Valimc.Data.{Float32, Grid, Mth}

  alias Valimc.Living.{
    Armor,
    Attributes,
    DamageSource,
    Durability,
    Health,
    Melee,
    OwnAttributes,
    Weapons
  }

  alias Valimc.Menus.Inventory
  alias Valimc.Player.Advancements.Events
  alias Valimc.Player.{CreativeInventory, ItemUse, Movement, Scores, Statistics, Use, Vitals}
  alias Valimc.Protocol.{CombatPackets, DamageTypes, Packets}
  alias Valimc.World
  alias Valimc.World.Region
  alias Valimc.World.Scoreboard.{Allies, Names}
  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @pi Float32.round(:math.pi())

  @doc """
  The pure part of a hit on a defender: `defender` holds `:position`, `:yaw`
  (where its head faces), `:invulnerable`, `:difficulty` (0 to 3) and
  `:blocking` (`{shield, ticks raised}` or nil), and `:pvp` (whether a
  player's hit counts, default true). `:ignored`, or
  `%{damage, blocked, shielded, shield_wear, knockback}`: the damage left after
  the shield, the share it blocked, whether a shield met the hit (even from
  the side), the shield's wear, and the knockback a partly
  blocked melee hit adds (`{power, direction}` or nil).
  """
  def plan(hit, defender) do
    source = hit.source
    attacker = hit[:attacker]

    damage =
      if DamageSource.scales_with_difficulty?(source, attacker != nil and not attacker.player),
        do: difficulty(defender.difficulty, Float32.round(hit.amount)),
        else: Float32.round(hit.amount)

    cond do
      defender.invulnerable and not DamageSource.is?(source, :bypasses_invulnerability) ->
        :ignored

      attacker != nil and attacker.player and not Map.get(defender, :pvp, true) ->
        :ignored

      # `Player.hurtServer`: a snowball still pushes.
      damage == 0.0 and hit[:pushes] != true ->
        :ignored

      true ->
        damage = max(0.0, damage)

        case block(hit, defender, damage) do
          nil ->
            %{damage: damage, blocked: 0.0, shielded: false, shield_wear: 0, knockback: nil}

          {blocks, blocked} ->
            # `blockedByItem`: a partly blocked melee hit knocks the blocker
            # back, unless its attacker has its own (a ravager's, handed
            # back by `hurt/2`).
            knockback =
              if blocked > 0.0 and blocked < damage and attacker != nil and
                   hit[:shield_from] == nil and not DamageSource.is?(source, :is_projectile),
                 do: {0.5, away(defender.position, hit[:position])}

            %{
              damage: Float32.round(damage - blocked),
              blocked: blocked,
              shielded: true,
              shield_wear: Melee.shield_wear(blocks.item_damage, blocked),
              knockback: knockback
            }
        end
    end
  end

  @doc """
  A hit that came to this session. One another player struck (`:blow`, what
  its attack goes on with) is answered with what it did, wherever that
  player is hosted (`Valimc.Player.Attack.landed/3`): `:hurt` as
  `hurtServer` returns it, the health before and after, and what this
  player's enchantments do to the attacker.
  """
  def struck(state, %{blow: blow} = hit) do
    before = state.player.living.health.value
    {result, state} = blow(state, Map.drop(hit, [:blow, :dismounts]))
    thrown = is_map_key(hit, :dismounts) and match?(%{vehicle: %{}}, state.player)
    state = if thrown, do: thrown(state), else: state

    outcome = %{
      hurt: result in [:hurt, :dead],
      thrown: thrown,
      previous: before,
      health: max(state.player.living.health.value, 0.0)
    }

    send(self(), {:player, hit.attacker.uuid, {:struck, blow, outcome}})
    state
  end

  # A mob's charge (VMC-046f3) may throw the player off what they ride.
  def struck(state, %{dismounts: true} = hit) do
    {_, state} = blow(state, Map.delete(hit, :dismounts))
    thrown(state)
  end

  def struck(state, hit), do: elem(blow(state, hit), 1)

  defp thrown(%{life_stage: :alive} = state), do: Valimc.Player.Riding.get_off(state)
  defp thrown(state), do: state

  # `stabAttack`: a spear's contact may only push, and its push does not
  # wait on the damage.
  defp blow(%{life_stage: :alive} = state, %{stab: {dealt, knocks}} = hit) do
    {extra, facing} = hit.extra_knockback
    hit = Map.drop(hit, [:stab, :extra_knockback])
    {result, state} = if dealt, do: hurt(state, hit), else: {:ignored, state}

    if knocks and state.life_stage == :alive do
      state = knockback(state, Melee.default_knockback(), facing)
      {result, if(extra > 0, do: knockback(state, extra, facing), else: state)}
    else
      {result, state}
    end
  end

  defp blow(state, hit), do: hurt(state, hit)

  @doc """
  Hurt the session's player with `hit` (`%{source, amount, attacker,
  position}` and optionally `:extra_knockback` and `:killer`).
  `{result, state}`: `:hurt` (also when a totem saved the player), `:dead`,
  `:blocked`, or `:ignored`.
  """
  def hurt(state, %{ram: {power, direction}} = hit) do
    {result, state} = hurt(state, Map.delete(hit, :ram))
    {result, if(state.life_stage == :alive, do: ram(state, hit, power, direction), else: state)}
  end

  def hurt(%{life_stage: :alive} = state, hit) do
    player = state.player

    defender = %{
      position: {player.x, player.y, player.z},
      yaw: player.yaw,
      invulnerable: player.abilities.invulnerable,
      difficulty: elem(Valimc.World.Clock.difficulty(), 0).level,
      blocking: blocking(state),
      pvp: harmable?(player, hit[:attacker])
    }

    case plan(hit, defender) do
      :ignored ->
        {:ignored, state}

      plan ->
        if plan.shielded, do: Statistics.used(state, elem(defender.blocking, 0))
        state = if plan.shield_wear > 0, do: wear_shield(state, plan.shield_wear), else: state

        state =
          case plan.knockback do
            {power, direction} -> knockback(state, power, direction)
            nil -> state
          end

        source = hit.source
        attacker = hit[:attacker]
        state = if plan.blocked > 0.0, do: disable_shield(state, hit), else: state

        # An attacker's own `blockedByItem` (VMC-044d5: a ravager's stun):
        # handed back to its owner, which answers with the player's push.
        state =
          case hit[:shield_from] do
            {_, _, _} = from when plan.blocked > 0.0 ->
              if DamageSource.is?(source, :is_projectile),
                do: state,
                else: blocked_by(state, attacker, from, defender.position)

            _ ->
              state
          end

        {state, damage} = helmet(state, source, plan.damage)

        {:ok, selected} =
          Health.hurt_window(
            state.player.living.health,
            damage,
            DamageSource.is?(source, :bypasses_cooldown)
          )

        if selected.accepted do
          blocked = plan.blocked > 0.0
          Events.hurt(player.uuid, hit, damage, blocked)
          Statistics.points(player.uuid, :damage_blocked_by_shield, plan.blocked)
          Events.struck(hit, %{hurt: true, taken: damage, blocked: blocked})
        end

        state =
          if selected.accepted,
            do: update_in(state.player.living, &Scores.struck(&1, attacker, source)),
            else: state

        {result, state} =
          Vitals.apply_damage(state, selected, source, nil,
            cause: attacker && attacker.entity_id,
            direct: (hit[:direct] || attacker) && (hit[:direct] || attacker).entity_id,
            blocked: plan.blocked > 0.0,
            killer: hit[:killer] || attacker_name(attacker),
            weapon: attacker[:mainhand],
            living: living?(attacker),
            by_player: attacker[:player] == true,
            parties: Valimc.Player.Enchantments.parties(state, hit)
          )

        # A totem's save (VMC-044d6) is a hit that took, without a hurt or a
        # death sound.
        {result, saved} = if result == :saved, do: {:hurt, true}, else: {result, false}

        fully = plan.blocked > 0.0 and plan.damage <= 0.0
        state = if plan.blocked > 0.0 and selected.notify, do: shield_sound(state), else: state

        state =
          if selected.notify and result in [:hurt, :dead] and not fully and
               not DamageSource.is?(source, :no_knockback) and
               not DamageSource.is?(source, :no_impact) do
            direction = hit[:direction] || away(defender.position, hit[:position])
            state = knockback(state, Melee.default_knockback(), direction)
            if plan.blocked == 0.0, do: tilt(state, direction), else: state
          else
            state
          end

        # `playSecondaryHurtSound`.
        state =
          if source == :thorns and selected.notify and not saved,
            do: sound(state, "minecraft:enchant.thorns.hit", 1.0, 1.0),
            else: state

        # A push the attacker adds when its hit takes (a hoglin's throw,
        # VMC-043d).
        state =
          case hit[:push] do
            {_, _, _} = push when result in [:hurt, :dead] ->
              push(state, push)

            # A warden's boom (VMC-045c), less what resists knockback.
            {:resisted, {x, y, z}} when result in [:hurt, :dead] ->
              left = 1.0 - knockback_resistance(state)
              push(state, {x * left, y * left, z * left})

            _ ->
              state
          end

        # What the attacker plays when its hit takes (a cube's attack
        # sound, VMC-043d).
        state =
          case hit[:taken_sound] do
            {name, source, position, volume, pitch} when result in [:hurt, :dead] ->
              <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
              packet = CombatPackets.sound(name, source, position, volume, pitch, seed)
              Movement.broadcast_player_packet(state, packet)
              send_packets(state, [packet])
              state

            _ ->
              state
          end

        state =
          case hit[:extra_knockback] do
            {power, direction} when power > 0 and result in [:hurt, :dead] ->
              knockback(state, power, direction)

            _ ->
              state
          end

        # An iron golem's hit throws the player up (VMC-044a2), less its
        # knockback resistance.
        state =
          case hit[:lift] do
            lift when is_number(lift) and result in [:hurt, :dead] -> lift(state, lift)
            _ -> state
          end

        # An arrow's Punch (`AbstractArrow.doKnockback`, VMC-037q).
        state =
          case hit[:punch] do
            {power, along} when result in [:hurt, :dead] -> punch(state, power, along)
            _ -> state
          end

        # A burning arrow or small fireball sets the player on fire (VMC-037o).
        state =
          case hit[:ignite] do
            ticks when is_integer(ticks) and result == :hurt ->
              living = state.player.living
              put_in(state.player.living, %{living | fire_ticks: max(living.fire_ticks, ticks)})

            _ ->
              state
          end

        # What the attacker's hit adds (VMC-043b: a husk's hunger; VMC-034o:
        # a tipped arrow's effects).
        added = List.wrap(hit[:effect]) ++ (hit[:effects] || [])

        state =
          if result == :hurt,
            do:
              Enum.reduce(added, state, fn {id, rung}, state ->
                case Valimc.Player.Vitals.apply_effect(state, id, [rung]) do
                  {:ok, _, next} -> next
                  _ -> state
                end
              end),
            else: state

        state =
          if result in [:hurt, :dead] and not fully do
            {stings, actions} = Enum.split_with(hit[:taken_actions] || [], &(&1 == :sting))
            if stings != [], do: stung_by(state, attacker, hit[:position])
            stuck = if stings != [], do: :stinger, else: hit[:lodges]
            state = if stuck, do: Valimc.Player.Lodged.stick(state, stuck), else: state
            Valimc.Player.Projectiles.hit_actions(state, actions, hit)
          else
            state
          end

        if result == :dead, do: feed(state, hit)

        state =
          if result in [:hurt, :dead] and match?(%{player: false}, attacker),
            do: put_in(state.player.living.last_mob_hurt, Valimc.World.GameTick.current()),
            else: state

        state =
          if result in [:hurt, :dead],
            do: Valimc.Player.Fights.struck(state, hit, not fully),
            else: state

        # Enchantments' post-attack effects of an attack (VMC-037q).
        state =
          if hit[:post_attack] == true and not fully,
            do: Valimc.Player.Enchantments.struck(state, hit, result),
            else: state

        {if(fully, do: :blocked, else: result), state}
    end
  end

  def hurt(state, _hit), do: {:ignored, state}

  # `DAMAGES_HELMET`: what is worn on the head wears and takes a quarter.
  defp helmet(state, source, damage) do
    equipment = Armor.equipment(state.inventory)

    if equipment[:head] != nil and DamageSource.is?(source, :damages_helmet) do
      infinite = state.player.abilities.infinite_materials

      {:ok, worn, broken} =
        Armor.wear(equipment, source, damage, infinite, &Valimc.Living.Enchant.wear/3, [:head])

      {Vitals.worn(state, worn, broken), Float32.round(damage * 0.75)}
    else
      {state, damage}
    end
  end

  # `ServerPlayer.indicateDamage`.
  defp tilt(state, {xd, zd}) do
    yaw = Float32.round(Mth.atan2(zd, xd) * 180.0 / @pi - state.player.yaw)
    send_packets(state, [Packets.hurt_animation(state.player.entity_id, yaw)])
    state
  end

  # A goat's ram (`RamTarget`, VMC-043k2) knocks back whether it took or
  # not; a shield that meets it wears once more and halves it.
  defp ram(state, hit, power, direction) do
    player = state.player
    hit = %{hit | source: DamageSource.new(:mob_attack)}

    defender = %{
      position: {player.x, player.y, player.z},
      yaw: player.yaw,
      blocking: blocking(state)
    }

    case block(hit, defender, hit.amount) do
      {blocks, blocked} when blocked > 0.0 ->
        wear = Melee.shield_wear(blocks.item_damage, blocked)
        state = if wear > 0, do: wear_shield(state, wear), else: state
        knockback(state, power * 0.5, direction)

      _ ->
        knockback(state, power, direction)
    end
  end

  # The `pvp` game rule (VMC-006d) and the teams.
  defp harmable?(player, %{player: true, uuid: attacker}),
    do: Allies.harmable?(attacker, player.uuid)

  defp harmable?(_player, _attacker), do: true

  @doc "A dragon part pushes first, then admits its living hit against the fresh session."
  def dragon_contact(%{life_stage: :alive} = state, hit, {dx, dy, dz}, wing) do
    if state.player.game_mode.current in [:creative, :spectator] do
      state
    else
      motion = state.player.motion
      {x, y, z} = motion.velocity
      velocity = {x + dx, y + dy, z + dz}
      state = put_in(state.player.motion.velocity, velocity)
      if dx != 0.0 or dy != 0.0 or dz != 0.0, do: Movement.send_velocity(state, velocity)
      at = state.player.living.last_mob_hurt
      recent = wing and at != nil and at >= Valimc.World.GameTick.current() - 2
      if hit.amount > 0.0 and not recent, do: elem(hurt(state, hit), 1), else: state
    end
  end

  def dragon_contact(state, _hit, _push, _wing), do: state

  # `push(x, y, z)` on the player, sent to its client.
  defp push(state, {px, py, pz}) do
    motion = state.player.motion
    {vx, vy, vz} = motion.velocity
    velocity = {vx + px, vy + py, vz + pz}
    state = %{state | player: %{state.player | motion: %{motion | velocity: velocity}}}
    Movement.send_velocity(state, velocity)
    state
  end

  # The section of this group a mob struck from.
  defp striker(state, {x, _, z}) do
    region = Grid.region_key(Grid.chunk_key(x, z))
    key = Grid.section(state.player.dimension, region, :section)

    with {:ok, {pid, _} = owner} <- World.existing_owner(key),
         true <- pid == self(),
         do: {:ok, owner}
  end

  # A sting that took, handed back to the bee (VMC-043j1).
  defp stung_by(state, %{player: false, uuid: uuid}, {_, _, _} = from) do
    with {:ok, owner} <- striker(state, from), do: Region.hit_taken(owner, uuid)
  end

  defp stung_by(_state, _attacker, _from), do: nil

  # What a skull killed heals the wither that shot it (VMC-045b2a).
  defp feed(state, %{feeds: {uuid, amount}, position: {_, _, _} = from}) do
    with {:ok, owner} <- striker(state, from), do: Region.feed(owner, uuid, amount)
  end

  defp feed(_state, _hit), do: nil

  # The block handed back to the mob that struck from `from` (its section in
  # this group): its push on the player, unless the player spectates.
  defp blocked_by(state, %{player: false, uuid: uuid}, from, at) do
    player = state.player

    with {:ok, owner} <- striker(state, from),
         {:ok, {_, _, _} = push} <- Region.blocked_by_item(owner, uuid, from, at),
         false <- player.game_mode.current == :spectator do
      push(state, push)
    else
      _ -> state
    end
  end

  defp blocked_by(state, _attacker, _from, _at), do: state

  # `Player.hurtServer`'s difficulty scaling.
  defp difficulty(0, _damage), do: 0.0
  defp difficulty(1, damage), do: min(Float32.round(Float32.round(damage / 2.0) + 1.0), damage)
  defp difficulty(2, damage), do: damage
  defp difficulty(3, damage), do: Float32.round(Float32.round(damage * 3.0) / 2.0)

  # `getItemBlockingWith`: a raised shield, after its block delay.
  defp blocking(state) do
    with %Use{blocking: true} = use <- state.active_use,
         %{} = shield <- Inventory.held(state.inventory, use.hand) do
      {shield, Use.elapsed(use)}
    else
      _ -> nil
    end
  end

  # `applyItemBlocking`: the shield and the share it blocks.
  defp block(hit, defender, damage) do
    with {shield, raised} <- defender.blocking,
         %{} = blocks <- Weapons.blocks_attacks(shield),
         true <- raised >= Melee.block_delay(blocks),
         false <- bypassed?(blocks, hit.source) do
      angle = Melee.blocking_angle(defender.position, defender.yaw, hit[:position])
      {blocks, Melee.blocked(blocks, DamageSource.type(hit.source), damage, angle, &in_set?/2)}
    else
      _ -> nil
    end
  end

  defp bypassed?(%{bypassed_by: set}, source),
    do: is_tuple(set) and in_set?(set, DamageSource.type(source))

  defp in_set?({:tag, tag}, type), do: DamageTypes.tag?(type, tag)
  defp in_set?({:types, types}, type), do: type in types

  # `hurtBlockingItem`: the shield in its hand wears.
  defp wear_shield(state, points) do
    use = state.active_use
    shield = Inventory.held(state.inventory, use.hand)
    creative = state.player.game_mode.current == :creative
    {after_shield, broken} = Durability.hurt_and_break(shield, points, creative)
    slot = if use.hand == :main, do: 36 + state.inventory.selected, else: 45
    state = ItemUse.broke(state, broken, use.hand)
    inventory = state.inventory |> Inventory.put(slot, after_shield) |> Inventory.advance()
    state = CreativeInventory.resync_inventory(%{state | inventory: inventory})
    if broken, do: ItemUse.stop_item_use(state), else: state
  end

  # `Player.blockUsingItem`: the weapon of a blocked melee hit (an axe), or a
  # mob that does so by itself (a warden, VMC-045c), puts the shield on
  # cooldown and lowers it.
  defp disable_shield(state, %{attacker: %{}} = hit) do
    direct = hit[:direct] || hit.attacker

    with %Use{} = use <- state.active_use,
         false <- DamageSource.is?(hit.source, :is_projectile),
         true <- direct.uuid == hit.attacker.uuid,
         seconds when seconds != nil <- disables(hit),
         %{} = shield <- Inventory.held(state.inventory, use.hand),
         %{} = blocks <- Weapons.blocks_attacks(shield),
         ticks when ticks > 0 <- Melee.disabled_ticks(blocks, seconds) do
      state = state |> Valimc.Player.Cooldowns.start(shield, ticks) |> ItemUse.stop_item_use()

      sound(state, blocks.disabled_sound, 0.8, Float32.round(0.8 + :rand.uniform() * 0.4))
    else
      _ -> state
    end
  end

  defp disable_shield(state, _hit), do: state

  # `getSecondsToDisableBlocking`.
  defp disables(%{disables: seconds}), do: seconds

  defp disables(%{attacker: %{mainhand: %{} = weapon}}),
    do: with(%{disables: seconds} <- Weapons.weapon(weapon), do: seconds)

  defp disables(_hit), do: nil

  # `BlocksAttacks.onBlocked`: the block sound at the blocker.
  defp shield_sound(state),
    do:
      sound(
        state,
        "minecraft:item.shield.block",
        1.0,
        Float32.round(0.8 + Float32.round(Float32.round(:rand.uniform()) * 0.4))
      )

  defp sound(state, name, volume, pitch) do
    %{x: x, y: y, z: z} = state.player
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    packet = CombatPackets.sound(name, "player", {x, y, z}, volume, pitch, seed)
    Movement.broadcast_player_packet(state, packet)
    send_packets(state, [packet])
    state
  end

  @doc """
  `knockback` on a player at `velocity` (on the ground or not), resisted by
  the knockback resistance of its `equipment` and `own` attributes.
  """
  def knockback_velocity(velocity, on_ground, power, direction, equipment, own \\ %{}),
    do: Melee.knockback(velocity, on_ground, power, direction, resistance(equipment, own))

  @doc "The session's player's knockback resistance."
  def knockback_resistance(state),
    do:
      resistance(Armor.equipment(state.inventory), Valimc.Living.attributes(state.player.living))

  defp resistance(equipment, own) do
    name = "minecraft:knockback_resistance"

    worn =
      for {slot, stack} <- equipment,
          {^name, id, amount, op} <- Weapons.modifiers(stack, slot),
          do: {id, amount, op}

    {base, modifiers} = OwnAttributes.merge(own, name, Weapons.player_base(name), worn)
    Attributes.value(name, base, modifiers)
  end

  # Knockback on the session's player: its new velocity reaches its client.
  defp knockback(state, power, direction) do
    motion = state.player.motion

    velocity =
      knockback_velocity(
        motion.velocity,
        motion.on_ground,
        power,
        direction,
        Armor.equipment(state.inventory),
        Valimc.Living.attributes(state.player.living)
      )

    state = %{state | player: %{state.player | motion: %{motion | velocity: velocity}}}
    Movement.send_velocity(state, velocity)
    state
  end

  defp lift(state, lift) do
    motion = state.player.motion
    resistance = knockback_resistance(state)
    {vx, vy, vz} = motion.velocity
    velocity = {vx, vy + lift * max(0.0, 1.0 - resistance), vz}
    state = %{state | player: %{state.player | motion: %{motion | velocity: velocity}}}
    Movement.send_velocity(state, velocity)
    state
  end

  # `doKnockback`: along the arrow's horizontal motion, `power * 0.6` less
  # the knockback resistance, and up 0.1.
  defp punch(state, power, {ax, az}) do
    resistance = max(0.0, 1.0 - knockback_resistance(state))
    length = :math.sqrt(ax * ax + az * az)

    if length < 1.0e-4 do
      state
    else
      scale = power * 0.6 * resistance / length
      motion = state.player.motion
      {vx, vy, vz} = motion.velocity
      velocity = {vx + ax * scale, vy + 0.1, vz + az * scale}
      state = %{state | player: %{state.player | motion: %{motion | velocity: velocity}}}
      Movement.send_velocity(state, velocity)
      state
    end
  end

  @doc "`dealDefaultKnockback`'s direction: from `position` towards `source` (reversed by knockback)."
  def away(_position, nil), do: {0.0, 0.0}
  def away({x, _, z}, {sx, _, sz}), do: {sx - x, sz - z}

  # Whether a living entity is behind it, not a projectile of nobody's.
  defp living?(%{player: true}), do: true
  defp living?(%{type: type}) when is_binary(type), do: Valimc.Data.EntityTypes.living?(type)
  defp living?(_attacker), do: false

  # The attacker's display name.
  defp attacker_name(%{player: true, uuid: uuid}) do
    with %{name: name} <- Allies.player(uuid), do: Names.player(name, uuid)
  end

  defp attacker_name(%{type: type, uuid: uuid}) when is_binary(type) do
    case Valimc.Data.EntityTypes.fetch(type) do
      %{description: name} -> Names.entity(type, uuid, Valimc.Text.translatable(name))
      _ -> nil
    end
  end

  defp attacker_name(_), do: nil
end
