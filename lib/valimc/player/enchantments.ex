defmodule Valimc.Player.Enchantments do
  @moduledoc """
  Enchantments' post-attack effects as a player meets them (VMC-037q,
  `EnchantmentHelper.doPostAttackEffectsWithItemSource`), through the
  engine (`Valimc.Living.Enchant`):

  - `struck/3`: a hit that hurt the player. Its worn pieces' effects run
    (enchanted victim: Thorns hurts the attacker and wears the piece), then
    those of a melee attacker's weapon (enchanted attacker: Fire Aspect sets
    the player alight).
  - `attacked/2`: what the player's own hit on a mob left for the player
    (the mob's Thorns), from the hurt mob's outcome.

  Actions on the player apply in its session; a hurt to a mob goes through
  the hurt path of the group that owns it.
  """
  alias Valimc.Data.{EffectTypes, EntityTypes, Grid}
  alias Valimc.Living.{Burning, DamageSource, Durability, Enchant}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{CreativeInventory, Vitals}
  alias Valimc.Protocol.DamageTypes
  alias Valimc.World
  alias Valimc.World.Region

  # Worn and held slots in `EquipmentSlot.VALUES` order, with their
  # inventory slots (the main hand's is the selected hotbar slot).
  @slots [mainhand: nil, offhand: 45, feet: 8, legs: 7, chest: 6, head: 5]
  @player EntityTypes.id("minecraft:player")

  @doc "The player as requirements read it."
  def view(state) do
    player = state.player

    Enchant.entity(
      type_id: @player,
      on_ground: player.motion.on_ground,
      fall_distance: player.motion.fall_distance * 1.0,
      player: {Atom.to_string(player.game_mode.current), player.food.level}
    )
  end

  @doc "`hit` (`Player.Hurt`'s) on the player as requirements read it, if an entity dealt it."
  def parties(state, %{attacker: %{type: _} = attacker, source: source} = hit) do
    direct = hit[:direct] || attacker

    %{
      this: view(state),
      attacker: attacker_view(attacker),
      direct: attacker_view(direct),
      damage: {DamageSource.id(source), direct.uuid == attacker.uuid}
    }
  end

  def parties(state, _hit), do: %{this: view(state)}

  @doc """
  A blow of the player at a body of type `target`: `source` is the damage's.
  """
  def blow(state, target, source) do
    player = view(state)

    %{
      this: Enchant.entity(type_id: EntityTypes.id(target)),
      attacker: player,
      direct: player,
      damage: {DamageSource.id(source), true}
    }
  end

  defp attacker_view(%{type: type}),
    do: Enchant.entity(type_id: if(type, do: EntityTypes.id(type)))

  @doc """
  The enchantments' per-tick effects on the player (VMC-037q,
  `LivingEntity.baseTick`): `runLocationChangedEffects` when its block
  position changes (Soul Speed's speed and wear on soul blocks), and each
  equipped piece's `tick` effects (Soul Speed's particles and sound). The
  active location effects and their modifiers are the session's
  (`enchant_location`).
  """
  def tick(%{life_stage: :alive, phase: :play} = state) do
    state = Valimc.Player.Projectiles.spin(state)
    player = state.player
    block = {floor(player.x), floor(player.y), floor(player.z)}

    location =
      Map.get(state, :enchant_location, %{block: nil, active: [], modifiers: %{}, items: %{}})

    view = moving_view(state)
    before = location.modifiers
    items = Map.new(@slots, fn {slot, _} -> {slot, Enchant.levels(piece(state, slot))} end)

    # A changed piece stops its location effects and the new one starts
    # (`collectEquipmentChanges`); a new block runs them all.
    {state, location} =
      Enum.reduce(@slots, {state, location}, fn {slot, _}, {state, location} ->
        old = Map.get(location.items, slot, [])

        if items[slot] == old do
          {state, location}
        else
          {actions, active} = Enchant.stop_location(slot, old, location.active)

          acc =
            Enum.reduce(
              actions,
              {state, %{location | active: active}},
              &location_action(&2, &1, slot)
            )

          if block == location.block, do: changed_in(acc, slot, items[slot], view), else: acc
        end
      end)

    location = %{location | items: items}

    {state, location} =
      if block != location.block do
        Enum.reduce(@slots, {state, %{location | block: block}}, fn {slot, _}, acc ->
          changed_in(acc, slot, items[slot], view)
        end)
      else
        {state, location}
      end

    state =
      state
      |> Map.put(:enchant_location, location)
      |> publish(before, location.modifiers)

    Enum.reduce(@slots, state, fn {slot, index}, state ->
      case Inventory.get(state.inventory, index || 36 + state.inventory.selected) do
        nil ->
          state

        stack ->
          case Enchant.levels(stack) do
            [] ->
              state

            levels ->
              :tick
              |> Enchant.entity_hook(levels, %{this: view}, slot)
              |> Enum.reduce(state, &tick_action(&2, &1))
          end
      end
    end)
  end

  def tick(state), do: state

  # The player as location and tick requirements read it: the block below
  # that affects its movement, its flying, its speed in blocks a second.
  defp moving_view(state) do
    player = state.player
    below = {floor(player.x), floor(player.y - 0.500001), floor(player.z)}

    affected =
      case World.View.block(World.View.new(player.dimension), below) do
        nil -> nil
        block_state -> Valimc.Data.Blocks.block_id(block_state)
      end

    {mx, _, mz} = player.motion.known_movement

    %{
      view(state)
      | affected_by: affected,
        flying: player.abilities.flying,
        horizontal_speed: :math.sqrt(mx * mx + mz * mz) * 20.0,
        tick_count: Valimc.World.GameTick.current(),
        can_see_sky: false
    }
  end

  defp piece(state, slot) do
    index = Keyword.fetch!(@slots, slot) || 36 + state.inventory.selected
    Inventory.get(state.inventory, index)
  end

  # `runLocationChangedEffects` of the piece in `slot`.
  defp changed_in(acc, _slot, [], _view), do: acc

  defp changed_in({state, location}, slot, levels, view) do
    {actions, active} = Enchant.location_changed(slot, levels, location.active, %{this: view})
    Enum.reduce(actions, {state, %{location | active: active}}, &location_action(&2, &1, slot))
  end

  defp location_action({state, location}, {:add_modifier, attribute, id, amount, op}, _slot) do
    modifiers =
      Map.update(
        location.modifiers,
        attribute,
        [{id, amount, op}],
        &(List.keydelete(&1, id, 0) ++ [{id, amount, op}])
      )

    {state, %{location | modifiers: modifiers}}
  end

  defp location_action({state, location}, {:remove_modifier, attribute, id}, _slot) do
    modifiers = Map.update(location.modifiers, attribute, [], &List.keydelete(&1, id, 0))
    {state, %{location | modifiers: modifiers}}
  end

  defp location_action({state, location}, {:item_damage, n}, slot) do
    index = Keyword.fetch!(@slots, slot) || 36 + state.inventory.selected
    {wear(state, index, n), location}
  end

  defp location_action({state, location}, {:replace_disk, spec}, _slot),
    do: {replace_disk(state, spec), location}

  defp location_action(acc, _action, _slot), do: acc

  # `ReplaceDisk.apply` (Frost Walker's ice): the disk's cells about the
  # player that pass the predicate become the effect's state
  # (`setBlockAndUpdate`), in their sections' owners. The owner sets a cell
  # only while it still holds what was read and, for `unobstructed`, no
  # living body stands in it. Its game event has no listener here.
  defp replace_disk(state, spec) do
    %{x: x, y: y, z: z, dimension: dimension} = state.player
    cells = Enchant.disk_positions({x, y, z}, spec.offset, spec.radius, spec.height)
    {"minecraft:" <> name, properties} = spec.state
    to = Valimc.Data.Blocks.state(name, Map.new(properties))
    blocks = read_blocks(dimension, Enum.uniq(cells ++ predicate_cells(spec.predicate, cells)))
    options = if unobstructed?(spec.predicate), do: [:updates, :unobstructed], else: [:updates]

    cells
    |> Enum.filter(&(Map.has_key?(blocks, &1) and passes?(spec.predicate, &1, blocks)))
    |> Enum.group_by(fn {cx, _, cz} -> Grid.section(dimension, Grid.chunk_key(cx, cz)) end)
    |> Enum.each(fn {key, group} ->
      with {:ok, owner} <- World.existing_owner(key) do
        Region.edit_blocks(
          owner,
          for(cell <- group, do: {:edit, cell, blocks[cell], to, nil, options})
        )
      end
    end)

    state
  end

  # The cells' states from their sections' owners; a cell none gives is left out.
  defp read_blocks(dimension, cells) do
    cells
    |> Enum.group_by(fn {cx, _, cz} -> Grid.section(dimension, Grid.chunk_key(cx, cz)) end)
    |> Enum.reduce(%{}, fn {key, group}, acc ->
      with {:ok, owner} <- World.existing_owner(key),
           {:ok, %{blocks: blocks}} <- Region.observe_blocks(owner, group) do
        Map.merge(acc, blocks)
      else
        _ -> acc
      end
    end)
  end

  defp predicate_cells({:all_of, predicates}, cells),
    do: Enum.flat_map(predicates, &predicate_cells(&1, cells))

  defp predicate_cells({_, {dx, dy, dz}, _}, cells),
    do: for({x, y, z} <- cells, do: {x + dx, y + dy, z + dz})

  defp predicate_cells(_predicate, _cells), do: []

  defp unobstructed?(:unobstructed), do: true
  defp unobstructed?({:all_of, predicates}), do: Enum.any?(predicates, &unobstructed?/1)
  defp unobstructed?(_predicate), do: false

  # `BlockPredicate.test` on what was read; `unobstructed` is the owner's.
  defp passes?(nil, _cell, _blocks), do: true
  defp passes?(:unobstructed, _cell, _blocks), do: true

  defp passes?({:all_of, predicates}, cell, blocks),
    do: Enum.all?(predicates, &passes?(&1, cell, blocks))

  defp passes?({kind, {dx, dy, dz}, what}, {x, y, z}, blocks) do
    case Map.fetch(blocks, {x + dx, y + dy, z + dz}) do
      {:ok, block_state} -> matches?(kind, what, block_state)
      :error -> false
    end
  end

  defp matches?(:tag, "minecraft:" <> _ = tag, block_state),
    do:
      Valimc.Data.Blocks.block_id(block_state) in Valimc.Protocol.Registries.members(
        "minecraft:block",
        tag
      )

  defp matches?(:blocks, names, block_state),
    do:
      ("minecraft:" <> Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(block_state))) in names

  # `FluidState.is(fluid)`: the source fluid (`minecraft:water`) or the
  # flowing one (`minecraft:flowing_water`).
  defp matches?(:fluids, names, block_state) do
    fluid = Valimc.Data.BlockFacts.fluid(block_state)

    fluid.kind != :empty and
      ("minecraft:" <> if(fluid.source, do: "", else: "flowing_") <> Atom.to_string(fluid.kind)) in names
  end

  @doc "The modifiers the active location effects add to `attribute` (Soul Speed's speed)."
  def location_modifiers(state, attribute),
    do:
      state
      |> Map.get(:enchant_location, %{modifiers: %{}})
      |> Map.get(:modifiers)
      |> Map.get(attribute, [])

  # The attributes whose location modifiers changed reach the client:
  # movement speed with the effects' (`Movement.publish_movement_speed/1`
  # reads `location_modifiers/2`), the others alone.
  defp publish(state, before, modifiers) when before == modifiers, do: state

  defp publish(state, before, modifiers) do
    changed =
      for attribute <- Enum.uniq(Map.keys(before) ++ Map.keys(modifiers)),
          Map.get(before, attribute, []) != Map.get(modifiers, attribute, []),
          do: attribute

    Enum.reduce(changed, state, fn
      "minecraft:movement_speed", state ->
        Valimc.Player.Movement.publish_movement_speed(state)

      "minecraft:" <> name = attribute, state ->
        fact = Valimc.Living.Attributes.fetch(name)

        Valimc.Protocol.Codec.send_packets(state, [
          Valimc.Protocol.Packets.attribute(
            state.player.entity_id,
            {fact["id"], Valimc.Living.Weapons.player_base(attribute),
             Map.get(modifiers, attribute, [])}
          )
        ])

        state
    end)
  end

  defp tick_action(state, {:particles, spec}) do
    player = state.player
    {:ok, %{"width" => width, "height" => height}} = Valimc.Living.PlayerBody.dimensions(player)
    {mx, my, mz} = player.motion.known_movement

    coordinate = fn {in_box, offset, scale}, position, center, span ->
      base = if in_box, do: center + (:rand.uniform() - 0.5) * span * scale, else: position
      base + offset
    end

    velocity = fn {scale, provider}, movement -> movement * scale + sample(provider) end
    {hx, hy} = {spec.horizontal, spec.vertical}

    position =
      {coordinate.(hx, player.x, player.x, width),
       coordinate.(hy, player.y, player.y + height / 2.0, height),
       coordinate.(hx, player.z, player.z, width)}

    packet =
      Valimc.Protocol.Particles.moving(
        spec.particle,
        position,
        {velocity.(spec.horizontal_velocity, mx), velocity.(spec.vertical_velocity, my),
         velocity.(spec.horizontal_velocity, mz)},
        sample(spec.speed)
      )

    Valimc.Player.Movement.broadcast_player_packet(state, packet)
    Valimc.Protocol.Codec.send_packets(state, [packet])
    state
  end

  defp tick_action(state, {:sound, name, volume, pitch}) do
    %{x: x, y: y, z: z} = state.player
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    packet = Valimc.Protocol.CombatPackets.sound(name, "player", {x, y, z}, volume, pitch, seed)
    Valimc.Player.Movement.broadcast_player_packet(state, packet)
    Valimc.Protocol.Codec.send_packets(state, [packet])
    state
  end

  defp tick_action(state, _action), do: state

  # `ClampedNormalFloat` and `TrapezoidFloat`.
  defp sample({:clamped_normal, [mean, deviation, min, max]}),
    do: (mean + :rand.normal() * deviation) |> max(min) |> min(max)

  defp sample({:trapezoid, [min, max, plateau]}) do
    side = (max - min - plateau) / 2.0
    min + :rand.uniform() * (max - min - side) + :rand.uniform() * side
  end

  defp sample({min, max}), do: min + :rand.uniform() * (max - min)
  defp sample(value), do: value

  @doc "The post-attack effects of `hit` (`Player.Hurt`'s) after it hurt the player."
  def struck(state, %{attacker: %{type: _} = attacker} = hit, result)
      when result in [:hurt, :dead] do
    direct = hit[:direct] || attacker
    ctx = parties(state, hit)

    state =
      Enum.reduce(@slots, state, fn {slot, index}, state ->
        index = index || 36 + state.inventory.selected

        case Inventory.get(state.inventory, index) do
          nil ->
            state

          stack ->
            :victim
            |> Enchant.post_attack(Enchant.levels(stack), slot, ctx)
            |> Enum.reduce(state, fn
              {_, {:item_damage, n}}, state -> wear(state, index, n)
              {:victim, action}, state -> on_self(state, action, attacker)
              {_, action}, state -> on_attacker(state, attacker, action)
            end)
        end
      end)

    # A melee hit's weapon (`doPostAttackEffects`: the attacker's weapon).
    case attacker do
      %{mainhand: %{} = weapon} when direct.uuid == attacker.uuid ->
        :attacker
        |> Enchant.post_attack(Enchant.levels(weapon), :mainhand, ctx)
        |> Enum.reduce(state, fn
          {:victim, action}, state -> on_self(state, action, attacker)
          _, state -> state
        end)

      _ ->
        state
    end
  end

  def struck(state, _hit, _result), do: state

  @doc "Actions a hurt mob's outcome left for the attacking player (its Thorns)."
  def attacked(state, %{post_attack: actions} = outcome, mob) do
    Enum.reduce(actions, state, &on_self(&2, &1, mob_attacker(mob, outcome)))
  end

  def attacked(state, _outcome, _mob), do: state

  defp mob_attacker(view, _outcome),
    do: %{uuid: view.uuid, entity_id: view.entity_id, player: false, type: view.type}

  # An action on the player itself.
  defp on_self(state, {:ignite, seconds}, _cause) do
    living = state.player.living
    factor = Valimc.Living.Armor.enchanted_value(attributes(state), "minecraft:burning_time")

    case Burning.ignite_seconds(
           living.fire_ticks,
           seconds,
           factor,
           state.player.abilities.invulnerable
         ) do
      {:ok, %{ticks: ticks}} -> put_in(state.player.living.fire_ticks, ticks)
      _ -> state
    end
  end

  defp on_self(state, {:mob_effect, "minecraft:" <> name, ticks, amplifier}, _cause) do
    case Vitals.apply_effect(state, EffectTypes.id(name), [{ticks, amplifier, false, true, true}]) do
      {:ok, _, state} -> state
      _ -> state
    end
  end

  defp on_self(state, {:damage, amount, type}, cause) do
    {_, state} =
      Valimc.Player.Hurt.hurt(state, %{
        source: DamageTypes.named(type),
        amount: amount,
        attacker: cause,
        direct: cause
      })

    state
  end

  defp on_self(state, {:exhaustion, amount}, _cause),
    do: Vitals.apply_effect_action(state, {:exhaust, amount})

  # An explosion at the player (Wind Burst's, `ExplodeEffect`): without a
  # damage type it hurts nothing, and with no source (`attribute_to_user`
  # false) it pushes every body in its reach, the player too, by its
  # knockback multiplier. It goes off at the owner of its section once this
  # callback ends, which hits the group's players through their sessions
  # (`Valimc.Player.Explosions`: the push and the packet with its gusts and
  # sound) and pushes the bodies, as a wind charge's burst does.
  defp on_self(state, {:explode, %{damage_type: nil} = spec}, _cause) do
    %{x: x, y: y, z: z, dimension: dimension} = state.player
    {ox, oy, oz} = spec.offset
    center = {x + ox, y + oy, z + oz}

    explosion =
      Valimc.World.Explosion.wind_burst(center, spec.radius, spec.knockback_multiplier || 1.0)

    with {:ok, {pid, epoch}} <-
           World.existing_owner(Grid.section(dimension, Grid.chunk_key(x + ox, z + oz))),
         do: send(pid, {:resource, epoch, {:explode, explosion}})

    state
  end

  defp on_self(state, _action, _cause), do: state

  # An action on the mob that hurt the player (Thorns' damage), through the
  # hurt path of the group that owns it, caused by the player.
  # Another player takes it in its own session.
  defp on_attacker(state, %{player: true, uuid: uuid}, {:damage, amount, type}) do
    player = state.player

    me = %{
      uuid: player.uuid,
      entity_id: player.entity_id,
      player: true,
      name: player.name,
      type: "minecraft:player",
      mainhand: Inventory.held(state.inventory, :main)
    }

    if uuid != player.uuid,
      do:
        send(
          self(),
          {:player, uuid,
           {:hurt,
            %{
              source: DamageTypes.named(type),
              amount: amount,
              attacker: me,
              direct: me,
              position: {player.x, player.y, player.z}
            }}}
        )

    state
  end

  defp on_attacker(state, attacker, {:damage, amount, type}) do
    player = state.player

    me = %{
      uuid: player.uuid,
      entity_id: player.entity_id,
      player: true,
      type: "minecraft:player",
      mainhand: Inventory.held(state.inventory, :main)
    }

    with %{} = view <- mob_view(state, attacker.uuid),
         {:ok, {pid, _} = owner} <-
           World.existing_owner(
             Grid.section(player.dimension, Grid.region_key(view.chunk), :section)
           ),
         true <- pid == self() do
      Region.hurt_entity(owner, attacker.uuid, %{
        source: DamageTypes.named(type),
        amount: amount,
        attacker: me,
        direct: me,
        position: {player.x, player.y, player.z}
      })
    end

    state
  end

  defp on_attacker(state, _attacker, _action), do: state

  defp mob_view(state, uuid) do
    %{x: x, z: z, dimension: dimension} = state.player
    {cx, cz} = Grid.chunk_key(x, z)
    chunks = for dx <- -1..1, dz <- -1..1, do: {cx + dx, cz + dz}
    {views, _} = World.visible_entities(MapSet.new(chunks, &Grid.section(dimension, &1)), chunks)
    Enum.find_value(views, fn {_, v} -> if Map.get(v, :uuid) == uuid, do: v end)
  end

  defp attributes(state),
    do: Valimc.Living.Armor.attributes(Valimc.Living.Armor.equipment(state.inventory))

  # `hurtAndBreak` of the piece in inventory slot `index` (Thorns' cost).
  defp wear(state, index, n) do
    stack = Inventory.get(state.inventory, index)
    creative = state.player.game_mode.current == :creative
    {after_wear, broken} = Durability.hurt_and_break(stack, n, creative)
    state = Valimc.Player.ItemUse.broke(state, broken, index)

    slots =
      if after_wear,
        do: Map.put(state.inventory.slots, index, after_wear),
        else: Map.delete(state.inventory.slots, index)

    inventory = %{state.inventory | slots: slots} |> Inventory.advance()
    CreativeInventory.resync_inventory(%{state | inventory: inventory})
  end
end
