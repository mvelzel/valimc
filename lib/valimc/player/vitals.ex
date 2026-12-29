defmodule Valimc.Player.Vitals do
  @moduledoc "Player vitals in the player's session: food, health, damage, death and respawn, burning, effects, environment and air (VMC-069)."

  alias Valimc.Protocol.{ClientTick, Packets}
  alias Valimc.Data.{BlockFacts, EffectTypes, Grid}

  import Valimc.Protocol.Codec,
    only: [send_packets: 2]

  alias Valimc.Menus.Inventory

  alias Valimc.Player.{
    ConsumeEffects,
    PlayerList,
    Food,
    Input,
    Life,
    Noise,
    Omens,
    OwnAttributes,
    Scores,
    Statistics
  }

  alias Valimc.World
  alias Valimc.World.GameRules

  alias Valimc.Living.{
    Air,
    Armor,
    Attributes,
    Burning,
    CombatLog,
    Damage,
    DamageSource,
    Effects,
    Freezing,
    Health
  }

  import Bitwise
  @hunger EffectTypes.id("hunger")
  @absorption EffectTypes.id("absorption")
  @wither EffectTypes.id("wither")
  @freezing EffectTypes.id("freezing")

  def apply_landing(state, nil), do: state

  def apply_landing(state, call) do
    # `Player.causeFallDamage`.
    if call.distance >= 2.0 and not state.player.abilities.may_fly,
      do: Statistics.award(state.player.uuid, :fall_one_cm, floor(call.distance * 100.0 + 0.5))

    # What the player's own wind charge or smash threw it (VMC-043m5).
    {distance, player} = Valimc.Player.Impulse.landed(state.player, call.distance)
    state = %{state | player: player}

    %{effects: effects, attributes: own} = state.player.living
    {:ok, jump} = Attributes.jump_boost(effects, own)

    {:ok, multiplier} =
      Attributes.effect_attribute(effects, "minecraft:fall_damage_multiplier", 1.0, own)

    {:ok, amount} =
      Valimc.Living.FallDamage.calculate(
        distance,
        call.multiplier,
        %Valimc.Living.FallDamage{
          safe_distance: jump.safe_distance,
          attribute_multiplier: multiplier.value
        }
      )

    if amount > 0 do
      if not state.player.abilities.may_fly, do: Valimc.Player.Dust.thud(state, amount)
      {:ok, selected} = Health.hurt_window(state.player.living.health, amount)
      opts = [fall: distance]
      {_, state} = apply_damage(state, selected, call.source, nil, opts)
      state
    else
      state
    end
  end

  def apply_void_damage(%{life_stage: :alive} = state) do
    {min_y, _height} = Valimc.World.Dimension.bounds()
    amount = Damage.void(state.player.y, min_y)

    if amount > 0 do
      {:ok, selected} = Health.hurt_window(state.player.living.health, amount)
      {_, state} = apply_damage(state, selected, :out_of_world)
      state
    else
      state
    end
  end

  def apply_void_damage(state), do: state

  @doc """
  A player whose head is in a block suffocates (`isInWall`, VMC-097i); else
  the damage outside the world border (VMC-027b), after the below-world check
  as in `LivingEntity.baseTick`.
  """
  def apply_wall_damage(%{life_stage: :alive} = state) do
    if in_wall?(state.player) do
      {:ok, selected} = Health.hurt_window(state.player.living.health, 1.0)
      {_, state} = apply_damage(state, selected, :in_wall)
      state
    else
      apply_border_damage(state)
    end
  end

  def apply_wall_damage(state), do: state

  @doc """
  `LivingEntity.pushEntities`' cramming: the player shares its place with as
  many as `max_entity_cramming`, `afoot` of them riding nothing. It hurts one
  time in four, if those alone are as many.
  """
  def apply_cramming(%{life_stage: :alive} = state, afoot) do
    if :rand.uniform(4) == 1 and afoot >= GameRules.get(:max_entity_cramming) do
      {:ok, selected} = Health.hurt_window(state.player.living.health, 6.0)
      {_, state} = apply_damage(state, selected, :cramming)
      state
    else
      state
    end
  end

  def apply_cramming(state, _afoot), do: state

  @doc "Whether a block that suffocates is over the eyes of `player`, awake and no spectator."
  def in_wall?(player) do
    if player.game_mode.current == :spectator or Map.get(player, :sleeping) != nil do
      false
    else
      {x, y, z} = Valimc.Living.Interaction.eye(player)
      half = Valimc.Data.Float32.round(Valimc.Data.Float32.round(0.6) * 0.8) / 2
      {low, high} = {y - 0.5e-6, y + 0.5e-6}
      view = World.View.new(player.dimension)

      slab = {x - half, low, z - half, x + half, high, z + half}
      {cx, cy, cz} = cell = {floor(x - half), floor(low), floor(z - half)}
      last = {floor(x + half), floor(high), floor(z + half)}

      # Nearly always one block, and that air.
      if cell == last do
        suffocates?(view, cell, slab)
      else
        {lx, ly, lz} = last
        cells = for bx <- cx..lx, by <- cy..ly, bz <- cz..lz, do: {bx, by, bz}
        Enum.any?(cells, &suffocates?(view, &1, slab))
      end
    end
  end

  defp suffocates?(view, cell, slab) do
    block = World.View.block(view, cell)

    is_integer(block) and BlockFacts.flag?(block, :suffocating) and
      (BlockFacts.flag?(block, :full_collision) or collides?(view, slab))
  end

  # Mud and a shulker box fill their cells only in part.
  defp collides?(view, slab) do
    context = Valimc.Physics.CollisionContext.empty()
    match?({:ok, true}, Valimc.Physics.Kernel.colliding?(view, slab, context))
  end

  defp apply_border_damage(state) do
    amount =
      Valimc.World.Border.damage(
        Valimc.World.Clock.border_physics(),
        state.player.x,
        state.player.z
      )

    if amount > 0 do
      {:ok, selected} = Health.hurt_window(state.player.living.health, amount)
      {_, state} = apply_damage(state, selected, :outside_border)
      state
    else
      state
    end
  end

  def apply_movement_exhaustion(%{player: %{abilities: %{invulnerable: true}}} = state, _),
    do: state

  def apply_movement_exhaustion(state, %{jump: jump, travel: travel})
      when jump == 0 and travel == 0,
      do: state

  def apply_movement_exhaustion(state, %{jump: jump, travel: travel}) do
    food = state.player.food |> Food.exhaust(jump) |> Food.exhaust(travel)
    player = %{state.player | food: food}
    if food != state.player.food, do: PlayerList.update(state.connection, player)
    %{state | player: player}
  end

  def tick_food(%{life_stage: :alive} = state) do
    phase = rem(state.simulation_clock.tick - state.food_tick_origin, 20)

    if Food.idle?(state.player.food, state.player.living.health, phase),
      do: state,
      else: advance_food(state, phase)
  end

  def tick_food(state), do: state

  def advance_food(state, phase) do
    {difficulty, regeneration} = World.Clock.survival()
    before = state.player
    previous = before.living.health

    {food, peaceful_heal} =
      Food.peaceful(before.food, previous, difficulty, regeneration, phase)

    health = heal(previous, peaceful_heal)
    {food, effect} = Food.tick(food, health, difficulty, regeneration)
    health = heal(health, effect.heal)

    state =
      if before.food != food or previous != health do
        player = %{before | food: food, living: %{before.living | health: health}}
        PlayerList.update(state.connection, player)
        %{state | player: player}
      else
        state
      end

    # Native replication observes health, food and whether saturation crossed zero.
    if previous.value != health.value or before.food.level != food.level or
         before.food.saturation == 0 != (food.saturation == 0),
       do: send_packets(state, [Valimc.Player.Packets.health(health, food)])

    if previous.value != health.value,
      do: send_packets(state, [Valimc.Player.Packets.player_health(state.player)])

    if effect.damage > 0 do
      {:ok, selected} = Health.hurt_window(health, effect.damage)
      {_, state} = apply_damage(state, selected, :starve)
      state
    else
      state
    end
  end

  def heal(health, amount) do
    if health.value > 0 and amount > 0 do
      {:ok, next} = Health.set(health, health.value + amount)
      next
    else
      health
    end
  end

  @doc """
  A player's hit through `Living.Damage`: falls and stalagmites spare a player
  who may fly, a client that has not loaded is immune, so is one the damage
  game rules spare, creative players' armor
  does not wear, and food pays the source's exhaustion.
  """
  def resolve_damage(player, inventory, selected, source, effects, parties \\ nil) do
    equipment = Armor.equipment(inventory)

    result =
      Damage.resolve(player.living, equipment, selected, source,
        effects: effects,
        parties:
          parties ||
            %{this: Valimc.Player.Enchantments.view(%{player: player, inventory: inventory})},
        invulnerable: player.abilities.invulnerable,
        immune:
          (source in [:fall, :stalagmite] and player.abilities.may_fly) or
            not Input.loaded?(player.input) or rule_immune?(source),
        infinite: player.abilities.infinite_materials,
        own: Valimc.Living.attributes(player.living)
      )

    case result do
      {:ok, %{living: living, equipment: worn, broken: broken, exhaustion: exhaustion} = hurt} ->
        Statistics.damaged(player.uuid, hurt.shares)
        food = if exhaustion, do: Food.exhaust(player.food, exhaustion), else: player.food

        inventory =
          if worn == equipment, do: inventory, else: Armor.put_equipment(inventory, worn)

        {:ok,
         %{
           player: %{player | living: living, food: food},
           inventory: inventory,
           broken: broken,
           taken: hurt.shares.taken
         }}

      reason ->
        reason
    end
  end

  @doc "The session once `equipment` wore, some of it (`broken`) to nothing."
  def worn(state, equipment, broken) do
    if equipment == Armor.equipment(state.inventory),
      do: state,
      else: put_worn(state, Armor.put_equipment(state.inventory, equipment), broken)
  end

  defp put_worn(state, inventory, broken) do
    for {slot, stack} <- broken, do: Valimc.Player.ItemUse.broke(state, stack, slot)

    if inventory == state.inventory do
      state
    else
      %{state | inventory: inventory}
      |> Valimc.Player.CreativeInventory.resync_inventory()
      |> Valimc.Player.ItemUse.publish_equipment()
    end
  end

  # `Player.isInvulnerableTo`: the damage game rules (VMC-006d) spare a player
  # drowning, falling, burning or freezing.
  defp rule_immune?(source) do
    cond do
      DamageSource.is?(source, :is_drowning) -> not GameRules.get(:drowning_damage)
      DamageSource.is?(source, :is_fall) -> not GameRules.get(:fall_damage)
      DamageSource.is?(source, :is_fire) -> not GameRules.get(:fire_damage)
      DamageSource.is?(source, :is_freezing) -> not GameRules.get(:freeze_damage)
      true -> false
    end
  end

  @doc """
  Apply a selected hit of `source` (`Health.hurt_window/3`). Options for a
  hit an entity dealt (VMC-037n): `:cause` and `:direct` (network ids in the
  damage event), `:blocked` (a shield took part of it: no damage event) and
  `:killer` (the killer's display name, for the death message) and
  `:weapon` (the stack in its main hand, named there when it has a name).
  `{result, state}`: `:hurt`, `:dead`, `:saved` (a totem kept the player
  alive), `:ignored` or `:immune`.
  """
  def apply_damage(state, selected, source, effects \\ nil, opts \\ []) do
    # `Player.hurtServer` sends the parrots off before anything stops it.
    state =
      if state.life_stage == :alive,
        do: Valimc.Player.Shoulders.struck(state, source),
        else: state

    result =
      if state.life_stage != :alive,
        do: :ignored,
        else:
          resolve_damage(
            state.player,
            state.inventory,
            selected,
            source,
            effects || state.player.living.effects,
            opts[:parties]
          )

    case result do
      reason when reason in [:ignored, :immune] ->
        {reason, state}

      {:ok, %{player: player, inventory: inventory, broken: broken, taken: taken}} ->
        health = player.living.health
        state = if taken != 0.0, do: logged(state, source, taken, opts), else: state

        if health.value < state.player.living.health.value,
          do: Noise.make(player, :entity_damage)

        state = put_worn(%{state | player: player}, inventory, broken)

        # A hurt sleeper gets up (`LivingEntity.hurtServer`, VMC-040a).
        state = Valimc.Player.Sleep.stop(state, true)

        # A totem in a hand saves the player at 1 health (VMC-044d6).
        protection = if health.value <= 0, do: death_protection(state, source)
        state = if protection, do: spend_protection(state, protection), else: state
        health = state.player.living.health

        state =
          if health.value <= 0 do
            state =
              state
              |> Valimc.Player.ItemUse.stop_item_use()
              |> Valimc.Player.Mining.cancel_mining()

            dead_state(state)
          else
            state
          end

        state =
          if health.value <= 0, do: Valimc.Player.Menus.close(state), else: state

        # A hurt that took (`lastDamageSource` is set) wakes Infested.
        if not Keyword.get(opts, :blocked, false), do: infested(state)
        PlayerList.update(state.connection, state.player)

        if selected.notify and not Keyword.get(opts, :blocked, false) do
          packet =
            Packets.damage_event(
              state.player.entity_id,
              DamageSource.type(source),
              opts[:cause],
              opts[:direct]
            )

          send_packets(state, [packet])
          Valimc.Player.Movement.broadcast_player_packet(state, packet)
        end

        if selected.notify and protection == nil and
             (health.value <= 0 or not DamageSource.in_tag?(source, "minecraft:no_hurt_sound")),
           do: hurt_sound(state, if(health.value <= 0, do: nil, else: source))

        # The protection's effects follow the damage event, as in `hurtServer`.
        state = if protection, do: protection_effects(state, protection), else: state

        send_packets(state, [
          Valimc.Player.Packets.health(state.player.living.health, state.player.food),
          Valimc.Player.Packets.player_health(state.player)
        ])

        state = Valimc.Player.Movement.publish_absorption(state)

        state =
          if health.value <= 0,
            do: death_notice(state, true, source),
            else: state

        result =
          cond do
            protection -> :saved
            health.value <= 0 -> :dead
            true -> :hurt
          end

        {result, continue_life(state)}
    end
  end

  # `playHurtSound`, or the death sound (a player's voice is at pitch 1), to
  # others: the player's client plays its own with the damage event.
  defp hurt_sound(%{player: %{x: x, y: y, z: z}} = state, source) do
    sound =
      if source, do: DamageSource.hurt_sound(source), else: "minecraft:entity.player.death"

    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    packet = Valimc.Protocol.CombatPackets.sound(sound, "player", {x, y, z}, 1.0, 1.0, seed)
    Valimc.Player.Movement.broadcast_player_packet(state, packet)
  end

  # `ServerPlayer.tellNeutralMobsThatIDied` (VMC-091): the sections within 32
  # blocks tell their mobs, those angry at this player forgive it.
  defp tell_mobs(%{player: %{x: x, y: y, z: z} = player}) do
    dimension = Map.get(player, :dimension, :overworld)
    event = {:died, {:player, player.uuid}, {floor(x), floor(y), floor(z)}}

    for(dx <- [-32, 33], dz <- [-32, 33], do: Grid.chunk_key(floor(x) + dx, floor(z) + dz))
    |> Enum.uniq_by(&Grid.region_key/1)
    |> Enum.each(fn chunk ->
      with {:ok, owner} <- World.existing_owner(Grid.section(dimension, chunk)),
           do: World.Region.mob_event(owner, event)
    end)
  end

  # `createWitherRose` of a player a wither killed (VMC-045b2b).
  defp leave_rose(%{x: x, y: y, z: z} = player) do
    dimension = Map.get(player, :dimension, :overworld)

    with {:ok, owner} <-
           World.existing_owner(Grid.section(dimension, Grid.chunk_key(floor(x), floor(z)))),
         do: World.Region.wither_rose(owner, {x, y, z})
  end

  def dead_state(state) do
    if GameRules.get(:forgive_dead_players), do: tell_mobs(state)
    credit = Scores.credit(state.player.living)
    Scores.died(state)
    if credit && credit.type == "minecraft:wither", do: leave_rose(state.player)
    taken = Noise.died(state.player, keeps_inventory?(state.player))

    %{
      state
      | player: Map.put(Life.die(state.player), :experience_taken, taken),
        motion_window: nil,
        pose_checked: nil,
        pose_generation: state.pose_generation + 1,
        life_stage: :sealing_death,
        fire_damage_due: false,
        fire_contacts_active: false
    }
  end

  @death_protection "minecraft:death_protection"

  @doc """
  `checkTotemDeathProtection`'s hand (VMC-044d6): the main hand, else the
  off hand, whose stack has death protection, as `{hand, stack, protection}`;
  nil when neither has it or the damage bypasses invulnerability (`/kill`).
  """
  def death_protection(state, source) do
    if not DamageSource.is?(source, :bypasses_invulnerability) do
      Enum.find_value([:main, :off], fn hand ->
        stack = Inventory.held(state.inventory, hand)

        case stack && Valimc.Protocol.ItemStack.component(stack, @death_protection) do
          %{} = protection -> {hand, stack, protection}
          _ -> nil
        end
      end)
    end
  end

  @doc "A death protection's cost: one of its stack, and the player at 1 health."
  def spend_protection(state, {hand, stack, _protection}) do
    slot = if hand == :main, do: 36 + state.inventory.selected, else: 45
    rest = if stack.count > 1, do: %{stack | count: stack.count - 1}
    Statistics.used(state, stack)
    Valimc.Player.Advancements.trigger(state.player.uuid, :used_totem, %{item: stack})
    inventory = state.inventory |> Inventory.put(slot, rest) |> Inventory.advance()
    {:ok, health} = Health.set(state.player.living.health, 1.0)

    %{state | inventory: inventory}
    |> put_in([Access.key(:player), Access.key(:living), Access.key(:health)], health)
    |> Valimc.Player.CreativeInventory.resync_inventory()
    |> Valimc.Player.ItemUse.publish_equipment()
  end

  @doc """
  A death protection's effects (`DeathProtection.applyEffects`): its death
  effects in order, then entity event 35 for the totem's animation and sound.
  """
  def protection_effects(state, {_hand, _stack, protection}) do
    state = ConsumeEffects.apply(state, protection["death_effects"] || [])
    packet = Valimc.Protocol.EntityPackets.entity_event(state.player.entity_id, 35)
    send_packets(state, [packet])
    Valimc.Player.Movement.broadcast_player_packet(state, packet)
    state
  end

  # What hurt the player, for its death message (VMC-097i).
  defp logged(state, source, taken, opts) do
    tick = state.simulation_clock.tick
    player = state.player

    by =
      opts[:killer] &&
        %{
          name: opts[:killer],
          weapon: opts[:weapon],
          living: opts[:living] != false,
          player: opts[:by_player] == true
        }

    place =
      case player do
        %{climbed: block} -> CombatLog.place(block)
        %{in_water: true} -> :water
        _ -> nil
      end

    entry = %{
      source: DamageSource.type(source),
      damage: taken,
      fall: opts[:fall] || player.motion.fall_distance,
      place: place,
      by: by
    }

    log = Map.get(state, :combat_log, %CombatLog{})
    alive = player.living.health.value > 0
    Map.put(state, :combat_log, CombatLog.record(log, tick, alive, entry))
  end

  @doc """
  The player after a move: what it climbed last (`getLastClimbablePos`), until
  it stands on something else. `view` is the one the move was judged by.
  """
  def climbed(%{x: x, y: y, z: z} = player, view) do
    {x, y, z} = {floor(x), floor(y), floor(z)}

    case World.View.block(view, {x, y, z}) do
      block when is_integer(block) ->
        cond do
          climbable?(view, {x, y, z}, block) -> Map.put(player, :climbed, block)
          player.motion.on_ground -> Map.delete(player, :climbed)
          true -> player
        end

      _ ->
        player
    end
  end

  # `trapdoorUsableAsLadder`: open, over a ladder that faces its way.
  defp climbable?(view, {x, y, z}, block) do
    climb = BlockFacts.climb(block)

    climb.climbable or
      (climb.trapdoor_open == true and
         case World.View.block(view, {x, y - 1, z}) do
           below when is_integer(below) ->
             BlockFacts.climb(below).ladder_facing == climb.trapdoor_facing

           _ ->
             false
         end)
  end

  def death_notice(state, announce, source \\ :fall) do
    name = Scores.name(state.player)
    log = Map.get(state, :combat_log, %CombatLog{})

    message =
      cond do
        not announce ->
          DamageSource.death_message(name, :generic)

        match?({:self_magic, _}, source) ->
          DamageSource.death_message(name, source)

        true ->
          victim = if is_binary(name), do: {:string, name}, else: name
          CombatLog.message(log, victim, CombatLog.credit(log, state.simulation_clock.tick))
      end

    message = if is_struct(message), do: message, else: Valimc.Text.encode(message)

    # `show_death_messages` off (VMC-006d): an empty death screen, no broadcast.
    shown = GameRules.get(:show_death_messages)
    announce = announce and shown

    send_packets(state, [
      Valimc.Player.Packets.player_pose(state.player),
      Valimc.Player.Packets.player_score(state.player),
      Packets.death(
        state.player.entity_id,
        if(shown, do: message, else: Valimc.Text.literal(""))
      ),
      Packets.death_animation(state.player.entity_id)
    ])

    Valimc.Player.Movement.broadcast_player_packet(
      state,
      Packets.death_animation(state.player.entity_id)
    )

    if announce, do: Scores.announce(state.player, message)
    state
  end

  # A death runs its stages at once: the inventory and the drops change in one
  # callback, so the group's commit makes them durable together (VMC-077i3).
  def continue_life(%{life_stage: :sealing_death, phase: :play} = state),
    do: continue_life(%{state | life_stage: :dropping})

  # The death drops scatter at once (`Player.dropAllDeathLoot`): the
  # inventory, but items with Curse of Vanishing are destroyed, and orbs worth
  # seven points a level, at most 100 (`getBaseExperienceReward`), none for a
  # spectator. The respawned player starts without experience. Outside its
  # group's sections the player keeps them until it is in one. With
  # `keep_inventory` (VMC-006d), and for a spectator, the inventory and
  # experience stay.
  def continue_life(%{life_stage: :dropping, phase: :play} = state) do
    state = Valimc.Player.Shoulders.leave(state)
    player = state.player
    keep = keeps_inventory?(player)
    {:ok, inventory, stacks, _destroyed} = Inventory.death(state.inventory, keep)
    # A sculk catalyst near takes them (`skipDropExperience`, VMC-051e).
    points =
      if keep or Map.get(player, :experience_taken, false),
        do: 0,
        else: min(player.progression.experience.level * 7, 100)

    orbs = Valimc.Entity.ExperienceOrbs.drop({player.x, player.y, player.z}, points)

    case Valimc.Player.Items.drop(state, inventory, stacks, :scattered, orbs) do
      {:ok, state} ->
        continue_life(%{state | life_stage: :dead})

      :error ->
        state
    end
  end

  # The respawn point decides where (VMC-040a): a bed or charged anchor, or
  # the world spawn.
  def continue_life(%{life_stage: :dead, respawn_requested: true} = state) do
    {state, spawn} = state |> Valimc.Player.Camera.clear() |> Valimc.Player.RespawnPoint.respawn()

    # `ServerPlayer.restoreFrom`: `keep_inventory` (or a spectator's death)
    # keeps the inventory and experience into the new life.
    keep = keeps_inventory?(state.player)
    player = Life.respawn(state.player, spawn, keep)

    state
    |> finish_respawn(player, if(keep, do: state.inventory))
    |> Valimc.Player.RespawnPoint.after_respawn()
    |> haunt()
  end

  def continue_life(state), do: state

  # Who died in a hardcore world only watches from then on (`handleClientCommand`).
  defp haunt(state) do
    if Valimc.World.Settings.get(:hardcore),
      do: elem(Valimc.Player.GameModes.set(state, :spectator), 1),
      else: state
  end

  defp keeps_inventory?(player),
    do: player.game_mode.current == :spectator or GameRules.get(:keep_inventory)

  def finish_respawn(state, player, inventory \\ nil) do
    # Post effects (`/posteffect`) do not survive a respawn, as in vanilla.
    post_effects =
      if Map.get(state.player, :post_effects, []) != [],
        do: [Valimc.Player.PostEffects.packet([])],
        else: []

    player = Map.put(player, :post_effects, [])

    state = %{
      state
      | life_stage: :alive,
        air_policy: :none,
        environment_effects: %{},
        movement_speed_view: nil,
        absorption_view: nil,
        jump_boost_view: nil,
        attack_speed_view: nil,
        effect_attributes_view: nil,
        fire_damage_due: false,
        fire_contacts_active: false,
        respawn_requested: false,
        food_tick_origin: state.simulation_clock.tick,
        client_tick: %ClientTick{},
        cooldowns: %{}
    }

    state =
      state
      |> Map.put(:recorded, nil)
      |> Map.delete(:combat_log)
      |> Valimc.Player.Waypoint.respawned()

    # A death in another dimension respawns in the spawn's (VMC-026b, VMC-077a).
    state
    |> Valimc.Player.Level.respawn(
      player,
      inventory || Inventory.new(player.abilities.infinite_materials),
      keep: 0,
      unload: true,
      motion: :reset,
      post_effects: post_effects
    )
    |> Valimc.Player.RecipeBook.limit()
  end

  def tick_burning(%{life_stage: stage} = state) when stage != :alive,
    do: %{state | fire_damage_due: false}

  def tick_burning(state) do
    living = state.player.living

    {:ok, burning} =
      Burning.tick(living.fire_ticks, false, false, state.player.abilities.invulnerable)

    player = %{state.player | living: %{living | fire_ticks: burning.ticks}}
    burning_now = burning.ticks > 0
    burning_before = living.fire_ticks > 0
    if burning_now != burning_before, do: PlayerList.update(state.connection, player)

    %{
      state
      | player: player,
        pose_checked: if(burning_before and not burning_now, do: nil, else: state.pose_checked),
        fire_damage_due:
          burning.ticks > 0 and not Damage.status_immune?(living.effects, :on_fire) and
            (state.fire_damage_due or burning.damage > 0)
    }
  end

  @doc "Add (`[rung]`) or `:remove` a live effect: `{:ok, changed, state}` or an error."
  def apply_effect(state, id, incoming) do
    living = state.player.living

    result =
      if incoming == :remove,
        do: Effects.remove(living.effects, id),
        else: Effects.add(living.effects, id, incoming)

    case result do
      {:ok, effects, changed} ->
        new = not Map.has_key?(living.effects, id)
        dose = if id == @absorption and incoming != :remove, do: elem(hd(incoming), 1)

        absorption =
          Health.reconcile_absorption(
            living.absorption,
            effects,
            dose,
            Valimc.Living.attributes(living)
          )

        living = %{living | effects: effects, absorption: absorption}
        living = if changed, do: Valimc.Living.renewed(living, id), else: living
        player = %{state.player | living: living}
        next = %{state | player: player}

        if changed do
          packet =
            if incoming == :remove,
              do: Packets.remove_effect(player.entity_id, id),
              else:
                Valimc.Living.Packets.update_effect(player.entity_id, id, hd(effects[id]), new)

          send_packets(next, [packet])
          if new and incoming != :remove, do: added_sound(next, id)
        end

        PlayerList.update(state.connection, player)
        {:ok, changed, publish_effect_attributes(next)}

      error ->
        error
    end
  end

  @infested EffectTypes.id("infested")

  @doc """
  What a dead player's effects do as its body goes (VMC-037p,
  `triggerOnDeathMobEffects`): its owner runs Wind Charged's burst,
  Weaving's cobwebs and Oozing's slimes at it.
  """
  def death_effects(%{player: %{living: %{effects: effects}} = player} = state)
      when map_size(effects) > 0 do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    cell = {floor(player.x), floor(player.y), floor(player.z)}
    actions = Valimc.Native.effect_removal(Map.keys(effects), cell, seed)

    if actions != [] do
      {:ok, dimensions} = Valimc.Data.PlayerPose.dimensions(:dying)
      at = {player.x, player.y, player.z}
      to_owner(state, {:effect_removal, at, dimensions["height"] * 1.0, actions})
    end

    :ok
  end

  def death_effects(_state), do: :ok

  # `InfestedMobEffect.onMobHurt` after a hit that took: silverfish from the
  # middle of the player's box, which its owner spawns.
  defp infested(%{player: %{living: %{effects: %{@infested => _}}} = player} = state) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)

    case Valimc.Native.effect_infested(seed, player.pitch * 1.0, player.yaw * 1.0) do
      [] ->
        :ok

      velocities ->
        {:ok, dimensions} = Valimc.Living.PlayerBody.dimensions(player)
        middle = player.y + Valimc.Data.Float32.round(dimensions["height"]) / 2.0
        to_owner(state, {:infested, {player.x, middle, player.z}, velocities})
    end
  end

  defp infested(_state), do: :ok

  defp to_owner(state, message) do
    {x, _, z} = {state.player.x, state.player.y, state.player.z}
    key = Valimc.Data.Grid.chunk_key(floor(x), floor(z))

    with {:ok, {pid, epoch}} <-
           Valimc.World.existing_owner(Valimc.Data.Grid.section(state.player.dimension, key)),
         do: send(pid, {:resource, epoch, message})
  end

  @doc """
  `MobEffect.onEffectAdded`: an omen's sound at the player, for it and
  those around.
  """
  def added_sound(state, id) do
    case Valimc.Data.EffectFacts.get(id).sound do
      nil ->
        :ok

      {_, sound} ->
        <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
        at = {state.player.x, state.player.y, state.player.z}
        packet = Valimc.Protocol.CombatPackets.sound(sound, "player", at, 1.0, 1.0, seed)
        Valimc.Player.Movement.broadcast_player_packet(state, packet)
        send_packets(state, [packet])
    end
  end

  @doc "The attributes effects and commands change, sent where they did."
  def publish_effect_attributes(state) do
    state
    |> Valimc.Player.Movement.publish_movement_speed()
    |> Valimc.Player.Movement.publish_absorption()
    |> Valimc.Player.Movement.publish_jump_boost()
    |> Valimc.Player.Attack.publish_speed()
    |> publish_effect_attributes_only()
  end

  @effect_only Enum.map(
                 ~w(max_health luck fall_damage_multiplier camera_distance scale
                    air_drag_modifier below_name_distance block_break_speed bounciness
                    friction_modifier gravity jump_strength movement_efficiency
                    name_tag_distance step_height),
                 &{"minecraft:" <> &1, Valimc.Living.Weapons.player_base("minecraft:" <> &1)}
               )

  # Health Boost's maximum health, Luck's luck and what only commands change
  # replicate when they do; a lower maximum clamps health
  # (`onAttributeUpdated`). They follow from the effects' levels and the
  # player's own attributes, looked at anew only once those change.
  defp publish_effect_attributes_only(state) do
    %{effects: effects, attributes: own, worn: worn} = state.player.living
    from = {for({id, [{_, amplifier, _, _, _} | _]} <- effects, do: {id, amplifier}), own, worn}

    if state.effect_attributes_view != nil and state.effect_attributes_view.from == from,
      do: state,
      else: derive_effect_attributes(state, from)
  end

  defp derive_effect_attributes(state, from) do
    living = state.player.living

    derived =
      Map.new(@effect_only, fn {name, _base} -> {name, OwnAttributes.attribute(state, name)} end)

    view = Map.new(derived, fn {name, {_, base, modifiers}} -> {name, {base, modifiers}} end)

    previous =
      if state.effect_attributes_view,
        do: state.effect_attributes_view.view,
        else: Map.new(@effect_only, fn {n, base} -> {n, {base, []}} end)

    if view == previous do
      %{state | effect_attributes_view: %{from: from, view: view}}
    else
      packets =
        for {name, _} <- @effect_only,
            view[name] != previous[name],
            do: Packets.attribute(state.player.entity_id, derived[name])

      send_packets(state, packets)

      state =
        put_max_health(
          state,
          Attributes.max_health(living.effects, Valimc.Living.attributes(living))
        )

      %{state | effect_attributes_view: %{from: from, view: view}}
    end
  end

  defp put_max_health(state, maximum) do
    health = state.player.living.health

    if health.maximum == maximum do
      state
    else
      next = %{health | maximum: maximum, value: min(health.value, maximum)}
      state = put_living(state, health: next)

      if next.value != health.value do
        PlayerList.update(state.connection, state.player)

        send_packets(state, [
          Valimc.Player.Packets.health(next, state.player.food),
          Valimc.Player.Packets.player_health(state.player)
        ])
      end

      state
    end
  end

  def tick_effects(%{life_stage: :alive, player: %{living: %{effects: effects}}} = state)
      when map_size(effects) > 0 do
    before_level = Attributes.absorption_level(effects)
    {effects, depleted} = Health.end_absorption(effects, state.player.living.absorption)
    # Bad Omen acts before the effects tick (VMC-044e2).
    {state, effects, held, omen_events, added} = Omens.bad_omen(state, effects)
    {:ok, after_effects, events} = Effects.tick(effects)
    after_effects = Map.merge(after_effects, held)
    events = omen_events ++ events
    events = if depleted, do: [{:remove, @absorption} | events], else: events
    # Requests read pre-decrement heads. Publish the final duration map to this
    # owner before health application can seal a durable death snapshot.
    state = put_living(state, effects: after_effects)

    state =
      if Map.has_key?(effects, @freezing),
        do: put_freezing(state, Freezing.chill(state.player.living.freezing)),
        else: state

    unsigned_age = band(state.simulation_clock.tick, 0xFFFFFFFF)
    age = if unsigned_age >= 2_147_483_648, do: unsigned_age - 4_294_967_296, else: unsigned_age

    next =
      Enum.reduce_while(Effects.periodic_ids(), state, fn id, current ->
        cond do
          current.life_stage != :alive ->
            {:halt, current}

          not Map.has_key?(effects, id) ->
            {:cont, current}

          true ->
            {:ok, action} =
              if id == @hunger,
                do: Effects.hunger(effects[id]),
                else: Effects.periodic(id, effects[id], age, current.player.living.health)

            {:cont, apply_effect_action(current, action)}
        end
      end)

    # An instantaneous effect (`/effect`'s; a potion's acts at once) does its
    # whole work each tick it has left: saturation feeds, instant health heals
    # and instant damage hurts (`HealOrHarmMobEffect.applyEffectTick`).
    next =
      for id <- Effects.instant_ids(), reduce: next do
        current ->
          case effects[id] do
            [{ticks, amplifier, _, _, _} | _] when ticks >= 1 or ticks == -1 ->
              if current.life_stage == :alive,
                do: apply_effect_action(current, Effects.instant_tick(id, amplifier)),
                else: current

            _ ->
              current
          end
      end

    living = next.player.living

    {next, events} =
      with :alive <- next.life_stage,
           {effects, true} <- Health.end_absorption(living.effects, living.absorption) do
        events = Enum.reject(events, fn event -> elem(event, 1) == @absorption end)
        {put_living(next, effects: effects), events ++ [{:remove, @absorption}]}
      else
        _ -> {next, events}
      end

    # Damage requests above spend the pre-expiry pool; promotion/removal then
    # clamps it to the final maximum without starting another dose.
    living = next.player.living

    next =
      if next.life_stage == :alive and
           before_level != Attributes.absorption_level(living.effects),
         do:
           put_living(next,
             absorption:
               Health.reconcile_absorption(
                 living.absorption,
                 living.effects,
                 nil,
                 Valimc.Living.attributes(living)
               )
           ),
         else: next

    next =
      Enum.reduce(events, next, fn
        {:update, _, _, false}, next -> next
        event, next -> renewed(next, elem(event, 1))
      end)

    packets =
      Enum.map(events, fn
        {:update, id, rung, _reapply} ->
          Valimc.Living.Packets.update_effect(next.player.entity_id, id, rung, false)

        {:remove, id} ->
          Packets.remove_effect(next.player.entity_id, id)
      end)

    send_packets(next, packets)
    # Observers see an ended or promoted effect's flags and swirls.
    if events != [], do: PlayerList.update(next.connection, next.player)

    next
    |> publish_effect_attributes()
    |> omens(effects, added)
  end

  def tick_effects(state), do: state

  # A Raid Omen Bad Omen gave this tick, and Raid Omen's last tick
  # (VMC-044e2): `ticked` are the effects as they ticked.
  defp omens(%{life_stage: :alive} = state, ticked, added) do
    state = if added, do: effect_change(state, Omens.raid_omen(), [added]), else: state
    {state, remove} = Omens.expired(state, ticked, state.player.living.effects)
    if remove, do: effect_change(state, Omens.raid_omen(), :remove), else: state
  end

  defp omens(state, _ticked, _added), do: state

  defp effect_change(state, id, incoming) do
    case apply_effect(state, id, incoming) do
      {:ok, _, state} -> state
      _ -> state
    end
  end

  # Twice for each move of each player.
  defp put_freezing(%{player: %{living: living} = player} = state, freezing),
    do: %{state | player: %{player | living: %{living | freezing: freezing}}}

  defp put_living(state, fields),
    do: %{state | player: %{state.player | living: struct!(state.player.living, fields)}}

  def reset_effect_fall(%{life_stage: :alive} = state) do
    if Attributes.resets_fall?(state.player.living.effects) do
      player = %{state.player | motion: %{state.player.motion | fall_distance: 0.0}}
      if player.motion != state.player.motion, do: PlayerList.update(state.connection, player)
      %{state | player: player}
    else
      state
    end
  end

  def reset_effect_fall(state), do: state

  def apply_effect_action(state, :none), do: state

  def apply_effect_action(state, {:exhaust, amount}) do
    if state.player.abilities.invulnerable do
      state
    else
      food = Food.exhaust(state.player.food, amount)
      player = %{state.player | food: food}
      if food != state.player.food, do: PlayerList.update(state.connection, player)
      %{state | player: player}
    end
  end

  def apply_effect_action(state, {:eat, nutrition, saturation}) do
    food = Food.eat(state.player.food, nutrition, saturation)
    player = %{state.player | food: food}
    if food != state.player.food, do: PlayerList.update(state.connection, player)
    %{state | player: player}
  end

  def apply_effect_action(state, {:heal, amount}) do
    health = heal(state.player.living.health, amount)

    if health.value == state.player.living.health.value do
      state
    else
      state = put_living(state, health: health)
      player = state.player
      PlayerList.update(state.connection, player)

      send_packets(state, [
        Valimc.Player.Packets.health(health, player.food),
        Valimc.Player.Packets.player_health(player)
      ])

      state
    end
  end

  def apply_effect_action(state, {:hurt, source, amount}) do
    {:ok, selected} = Health.hurt_window(state.player.living.health, amount)
    {_, state} = apply_damage(state, selected, source)
    state
  end

  def observe_burning(%{life_stage: stage} = state, _, _, _) when stage != :alive,
    do: %{state | fire_damage_due: false}

  def observe_burning(state, fluid, due, _powder) do
    state = if due, do: %{state | fire_quiet: max(state.fire_quiet - 1, 0)}, else: state

    # Burn requests are bounded while geometry is delayed. They are consumed only
    # against this fresh body sample; lava suppresses the concurrent on-fire hit.
    pending = state.fire_damage_due
    state = %{state | fire_damage_due: false}

    state =
      if pending and not fluid.lava do
        {:ok, selected} = Health.hurt_window(state.player.living.health, 1.0)
        {_, next} = apply_damage(state, selected, :on_fire, state.environment_effects)
        next
      else
        state
      end

    if state.life_stage != :alive or state.player.game_mode.current == :spectator do
      %{state | fire_contacts_active: false}
    else
      previous = state.player.living.fire_ticks
      frozen = state.player.living.freezing.frozen_ticks > 0
      state = %{state | fire_contacts_active: fluid.fire_contacts.active}
      if due, do: snowflakes(state, Map.get(fluid.fire_contacts, :snow, []))

      state =
        if due do
          Enum.reduce_while(fluid.fire_contacts.operations, state, fn operation, state ->
            if state.life_stage == :alive,
              do: {:cont, apply_fire_contact(state, operation)},
              else: {:halt, state}
          end)
        else
          state
        end

      if due and state.life_stage == :alive do
        state =
          if Map.get(fluid, :rain, false) and Valimc.World.Clock.weather().wet,
            do: apply_fire_contact(state, :extinguish),
            else: state

        # `applyEffectsFromBlocks`: put out, or thawed by a fire.
        %{fire_ticks: ticks, freezing: %{frozen_ticks: cold}} = state.player.living

        state =
          if (previous > 0 and ticks <= 0) or (frozen and cold <= 0),
            do: hiss(state),
            else: state

        ticks = if ticks <= 0 and ticks <= previous, do: -20, else: ticks
        put_living(state, fire_ticks: ticks)
      else
        state
      end
    end
  end

  # `PowderSnowBlock.entityInside`: a player walking with their feet in powder
  # snow raises a snowflake over each block of it, half the time.
  defp snowflakes(_state, []), do: :ok

  defp snowflakes(%{player: player} = state, cells) do
    {mx, _, mz} = player.motion.known_movement
    feet = {floor(player.x), floor(player.y), floor(player.z)}

    if (mx != 0.0 or mz != 0.0) and feet in cells do
      for {_, y, _} <- cells, :rand.uniform(2) == 1 do
        drift = {snow_drift(), snow_drift()}

        flake = Valimc.Protocol.CombatPackets.snowflake({player.x, y + 1.0, player.z}, drift)
        send_packets(state, [flake])
        Valimc.Player.Movement.broadcast_player_packet(state, flake)
      end
    end

    :ok
  end

  defp snow_drift, do: (:rand.uniform() * 2 - 1) / 12

  def apply_fire_contact(state, :clear_freeze) do
    freezing = state.player.living.freezing
    put_living(state, freezing: %{freezing | frozen_ticks: 0})
  end

  def apply_fire_contact(state, :fire_ignite) do
    {:ok, ignition} =
      Burning.fire(
        state.player.living.fire_ticks,
        false,
        burning_time(state),
        state.player.abilities.invulnerable
      )

    put_living(state, fire_ticks: ignition.ticks)
  end

  def apply_fire_contact(state, :lava_ignite) do
    {:ok, ignition} =
      Burning.lava(
        state.player.living.fire_ticks,
        false,
        burning_time(state),
        state.player.abilities.invulnerable
      )

    put_living(state, fire_ticks: ignition.ticks)
  end

  def apply_fire_contact(state, :lava_hurt),
    do: apply_fire_contact(state, {:damage, :lava, 4.0})

  def apply_fire_contact(state, {:damage, source, amount}) do
    {:ok, selected} = Health.hurt_window(state.player.living.health, amount)
    {_, state} = apply_damage(state, selected, source)
    state
  end

  # `WitherRoseBlock.entityInside`.
  def apply_fire_contact(state, {:wither, ticks}) do
    {difficulty, _} = Valimc.World.Clock.difficulty()

    if difficulty.level == 0 or state.player.abilities.invulnerable do
      state
    else
      {:ok, _, state} = apply_effect(state, @wither, [{ticks, 0, false, true, true}])
      state
    end
  end

  # The powder snow or cauldron that puts it out breaks or loses a level
  # (VMC-005f), where the player may change it.
  def apply_fire_contact(state, {:douse, {x, _, z} = cell}) do
    with true <- state.player.living.fire_ticks > 0,
         true <- Valimc.Admin.Protection.may_interact?(state.player.uuid, cell),
         {:ok, owner} <-
           World.existing_owner(Grid.section(state.player.dimension, Grid.chunk_key(x, z))),
         do: World.Region.bucket(owner, {:douse, cell, true})

    state
  end

  def apply_fire_contact(state, :extinguish) do
    {:ok, ticks} = Burning.clear(state.player.living.fire_ticks)
    put_living(state, fire_ticks: ticks)
  end

  @doc "`extinguishFire`: the flames go out, with their hiss, at most once in 20 ticks."
  def doused(%{player: %{living: %{fire_ticks: ticks}}} = state) when ticks > 0 do
    state = state |> hiss() |> apply_fire_contact(:extinguish)
    PlayerList.update(state.connection, state.player)
    state
  end

  def doused(state), do: state

  # `playEntityOnFireExtinguishedSound`: heard once a second at most.
  defp hiss(%{fire_quiet: quiet} = state) when quiet > 0, do: state

  defp hiss(state) do
    pitch = 1.6 + (:rand.uniform() - :rand.uniform()) * 0.4
    %{x: x, y: y, z: z} = state.player
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    hiss = "minecraft:entity.generic.extinguish_fire"
    packet = World.Sounds.packet(hiss, :player, {x, y, z}, seed, pitch, 0.7)
    Valimc.Player.Movement.broadcast_player_packet(state, packet)
    send_packets(state, [packet])
    %{state | fire_quiet: 20}
  end

  defp burning_time(state), do: OwnAttributes.worn(state).burning_time

  def observe_environment(state, powder, submerged, eye_water, fluid) do
    due = state.simulation_due
    previous = state.player.living.freezing
    effect = Map.has_key?(state.player.living.effects, @freezing)

    # Asked only where the answer counts: where it is cold, or with a hit due.
    allowed =
      not (powder or effect or previous.chill or previous.damage_due) or
        Freezing.can_freeze?(
          state.player.game_mode.current == :spectator,
          state.player.living.fire_ticks > 0,
          Armor.equipment(state.inventory)
        )

    freezing = Freezing.observe(previous, powder, effect, state.simulation_due, allowed)
    state = observe_burning(put_freezing(state, freezing), fluid, due, powder)
    {damage_due, freezing} = Freezing.consume_damage(state.player.living.freezing, allowed)
    state = put_freezing(state, freezing)
    player = state.player

    cold = freezing.frozen_ticks != previous.frozen_ticks

    if cold or (previous.powder_snow and not powder),
      do: send_packets(state, [Valimc.Player.Packets.player_environment(player)])

    state =
      if cold or freezing.frozen_ticks > 0,
        do: Valimc.Player.Movement.publish_movement_speed(state),
        else: state

    player = Map.put(player, :in_water, Map.get(fluid, :water, false))
    PlayerList.update(state.connection, player)
    state = %{state | player: player, simulation_due: false, mining_water: eye_water}
    state = if due, do: observe_air(state, submerged), else: state

    if damage_due do
      {:ok, selected} = Health.hurt_window(state.player.living.health, Freezing.damage(effect))
      {_, state} = apply_damage(state, selected, :freeze, state.environment_effects)
      state
    else
      state
    end
  end

  defp renewed(%{player: %{living: living} = player} = state, id),
    do: %{state | player: %{player | living: Valimc.Living.renewed(living, id)}}

  def observe_air(state, submerged) do
    previous = state.player.living.air_supply

    # Above water nothing asks for it.
    oxygen =
      if submerged,
        do:
          Armor.oxygen_bonus(
            Armor.equipment(state.inventory),
            Valimc.Living.attributes(state.player.living)
          ),
        else: 0.0

    spend = submerged and not state.player.abilities.invulnerable and state.air_policy == :none
    draw = if oxygen > 0 and spend, do: :rand.uniform_real(), else: 0.0

    {air, damage} =
      Air.tick(
        previous,
        submerged,
        state.player.abilities.invulnerable,
        oxygen,
        draw,
        state.air_policy
      )

    state = if air != previous, do: put_living(state, air_supply: air), else: state
    player = state.player

    if air != previous do
      send_packets(state, [Valimc.Player.Packets.player_air(player)])
      PlayerList.update(state.connection, player)
    end

    if damage > 0 do
      bubbles = Packets.drowning_bubbles(player.entity_id)
      send_packets(state, [bubbles])
      Valimc.Player.Movement.broadcast_player_packet(state, bubbles)
      {:ok, selected} = Health.hurt_window(player.living.health, damage)
      {_, state} = apply_damage(state, selected, :drown, state.environment_effects)
      state
    else
      state
    end
  end
end
