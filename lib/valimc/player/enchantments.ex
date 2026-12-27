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

  What they do to the player applies in its session (`act/4`). What they do to
  another or in the world the group it happens in does, once the session's
  callback has ended (`Valimc.World.Section.Enchanted`).
  """
  import Bitwise, only: [&&&: 2]
  alias Valimc.Data.{EffectTypes, EntityTypes, Grid}
  alias Valimc.Living.{Armor, Burning, DamageSource, Durability, Enchant, Spear}
  alias Valimc.Menus.Inventory

  alias Valimc.Player.{
    Attack,
    CreativeInventory,
    Gliding,
    Impulse,
    Kinetics,
    PlayerList,
    PlayerTag,
    Vitals
  }

  alias Valimc.Protocol.DamageTypes
  alias Valimc.World

  # Worn and held slots in `EquipmentSlot.VALUES` order, with their
  # inventory slots (the main hand's is the selected hotbar slot).
  @slots [mainhand: nil, offhand: 45, feet: 8, legs: 7, chest: 6, head: 5]
  @player EntityTypes.id("minecraft:player")
  # The slots as commands number them.
  @numbers %{mainhand: 98, offhand: 99, feet: 100, legs: 101, chest: 102, head: 103}

  @doc "The player of a session, or of its `player` and `inventory`, as requirements read it."
  def view(%{player: player, inventory: inventory} = state) do
    equipment = Armor.equipment(inventory)
    flags = get_in(player, [Access.key(:input, %{}), Access.key(:shared_flags, 0)]) || 0

    states =
      for {state, true} <- [
            on_fire: player.living.fire_ticks > 0,
            sneaking: (flags &&& 0x02) != 0,
            sprinting: (flags &&& 0x08) != 0,
            swimming: (flags &&& 0x10) != 0
          ],
          do: state

    equipment
    |> Enchant.condition(player.living.effects, states)
    |> Map.merge(%{
      type_id: @player,
      on_ground: player.motion.on_ground,
      in_water: Map.get(player, :in_water, false),
      fall_flying: Gliding.gliding?(player),
      vehicle: Map.get(player, :vehicle) != nil,
      fall_distance: player.motion.fall_distance * 1.0,
      flying: player.abilities.flying,
      player: {Atom.to_string(player.game_mode.current), player.food.level},
      who:
        Enchant.known("minecraft:player", {player.x, player.y, player.z},
          uuid: player.uuid,
          name: player.name,
          slots: for({slot, stack} <- equipment, into: %{}, do: {@numbers[slot], stack}),
          data: fn -> PlayerTag.read(state) end
        )
    })
    |> Enchant.entity()
  end

  @doc """
  The player as a hit's attacker and as `Valimc.World.Section.Enchanted.act/5` takes whom an
  action affects.
  """
  def who(state) do
    player = state.player
    {:ok, %{"width" => width, "height" => height}} = Valimc.Living.PlayerBody.dimensions(player)

    state
    |> Attack.attacker(Inventory.held(state.inventory, :main))
    |> Map.merge(%{
      source: "player",
      silent: false,
      size: {width, height},
      position: {player.x, player.y, player.z},
      movement: player.motion.known_movement,
      rotation: {player.yaw, player.pitch}
    })
  end

  @doc "`hit` (`Player.Hurt`'s) on the player as requirements read it, if an entity dealt it."
  def parties(state, %{attacker: %{type: _} = attacker, source: source} = hit) do
    direct = hit[:direct] || attacker

    %{
      this: view(state),
      attacker: attacker_view(attacker, hit[:seen], hit[:position]),
      direct: attacker_view(direct, hit[:seen], hit[:position]),
      damage: {DamageSource.id(source), direct.uuid == attacker.uuid}
    }
  end

  def parties(state, _hit), do: %{this: view(state)}

  @doc """
  A blow of the player at `struck`, a published body or player: `source` is the damage's.
  """
  def blow(state, struck, source) do
    player = view(state)

    %{
      this: struck_view(struck),
      attacker: player,
      direct: player,
      damage: {DamageSource.id(source), true}
    }
  end

  defp struck_view(%{type: type, at: at, uuid: uuid}),
    do: Enchant.entity(type_id: EntityTypes.id(type), who: known(type, at, uuid))

  # (Of the player's own blow there is what its session saw.)
  defp attacker_view(%{type: type, uuid: uuid}, seen, at) do
    view = seen || Enchant.entity(type_id: if(type, do: EntityTypes.id(type)))
    if type && at, do: Map.put(view, :who, known(type, at, uuid)), else: view
  end

  # Of another there is what is published of it.
  defp known("minecraft:player" = type, at, uuid) do
    case PlayerList.find(uuid) do
      {_, player} ->
        data = fn -> PlayerTag.read(%{player: player, inventory: Inventory.new(false)}) end
        Enchant.known(type, at, uuid: uuid, name: player.name, data: data)

      nil ->
        Enchant.known(type, at, uuid: uuid)
    end
  end

  defp known(type, at, uuid), do: Enchant.known(type, at, uuid: uuid)

  defp thundering?(%{player: player}),
    do: World.Attributes.moment(player.dimension).thunder > 0.9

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

    source = {state.inventory.slots, state.inventory.selected}

    # Nothing worn or held is enchanted, as when it was last looked at.
    if Map.get(location, :plain) === source do
      located(state, %{location | block: block})
    else
      items = Map.new(@slots, fn {slot, _} -> {slot, Enchant.levels(piece(state, slot))} end)
      plain = items == location.items and Enum.all?(items, &(elem(&1, 1) == []))
      location = Map.put(location, :plain, if(plain, do: source))
      tick(state, location, block, items)
    end
  end

  def tick(state), do: state

  defp tick(state, location, block, items) do
    # (Read once where something asks for it.)
    view = if Enum.any?(items, &(elem(&1, 1) != [])), do: here(state)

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

    state = located(state, location)

    for {slot, _} <- @slots, items[slot] != [], reduce: state do
      state ->
        :tick
        |> Enchant.entity_hook(items[slot], %{this: view}, slot)
        |> Enum.reduce(state, &act(&2, &1, nil, slot))
    end
  end

  defp located(state, location),
    do: state |> Map.put(:enchant_location, location) |> Valimc.Player.OwnAttributes.refresh()

  @doc """
  `view/1` with what requirements ask of the world: the block below that affects its movement
  and whether it sees the sky, and its flying and speed in blocks a second.
  """
  def here(state) do
    player = state.player
    below = {floor(player.x), floor(player.y - 0.500001), floor(player.z)}

    level = World.View.new(player.dimension)

    affected =
      case World.View.block(level, below) do
        nil -> nil
        block_state -> Valimc.Data.Blocks.block_id(block_state)
      end

    {mx, _, mz} = player.motion.known_movement

    %{
      view(state)
      | affected_by: affected,
        horizontal_speed: :math.sqrt(mx * mx + mz * mz) * 20.0,
        tick_count: Valimc.World.GameTick.current(),
        can_see_sky:
          World.Lightning.sees_sky?(level, {floor(player.x), floor(player.y), floor(player.z)})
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

  defp location_action({state, location}, action, slot),
    do: {act(state, action, nil, slot), location}

  @doc "The post-attack effects of `hit` (`Player.Hurt`'s) after it hurt the player."
  def struck(state, %{attacker: %{type: _} = attacker} = hit, result)
      when result in [:hurt, :dead] do
    direct = hit[:direct] || attacker
    here = here(state)
    {thunders, sky} = hit[:weather] || {thundering?(state), here.can_see_sky}
    met = %{this: %{here | can_see_sky: sky}, thundering: thunders}
    ctx = state |> parties(hit) |> Map.merge(met)

    # Of what the player wears.
    state =
      for {slot, _} <- @slots, levels = Enchant.levels(piece(state, slot)), levels != [] do
        {slot, Enchant.post_attack(:victim, levels, slot, ctx)}
      end
      |> Enum.reduce(state, fn {slot, actions}, state ->
        Enum.reduce(actions, state, fn
          {_, {:item_damage, _} = wear}, state -> act(state, wear, nil, slot)
          {:victim, action}, state -> act(state, action, nil, slot)
          {:damaging_entity, action}, state -> on(state, direct, action)
          {_, action}, state -> on(state, attacker, action)
        end)
      end)

    # Of what it was hit with (`doPostAttackEffects`): an attacker's weapon, an arrow's bow.
    case attacker do
      %{mainhand: %{} = weapon} ->
        :attacker
        |> Enchant.post_attack(Enchant.levels(weapon), :mainhand, ctx)
        |> Enum.reduce(state, fn
          {:victim, action}, state when elem(action, 0) != :item_damage ->
            act(state, action, attacker)

          {:damaging_entity, action}, state ->
            on(state, direct, action, attacker)

          {_, action}, state ->
            on(state, attacker, action, attacker)
        end)

      _ ->
        state
    end
  end

  def struck(state, _hit, _result), do: state

  @doc """
  Actions a hurt mob's outcome left for the attacking player: those of its weapon and those of
  what the mob wears (its Thorns).
  """
  def attacked(state, %{post_attack: actions}, mob) do
    by = %{
      uuid: mob.uuid,
      entity_id: mob.entity_id,
      player: false,
      type: mob.type,
      mainhand: nil,
      position: mob.at
    }

    Enum.reduce(actions, state, &act(&2, &1, by, :mainhand))
  end

  def attacked(state, _outcome, _mob), do: state

  @doc """
  `action` on the player (`EnchantmentEntityEffect.apply`) of the enchanted item that `by` holds
  or wears (a hit's attacker), or the player in `slot` where that is nil.
  """
  def act(state, action, by, slot \\ :mainhand)

  def act(state, {:ignite, seconds}, _by, _slot) do
    living = state.player.living
    factor = Armor.enchanted_value(attributes(state), "minecraft:burning_time")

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

  def act(state, {:mob_effect, "minecraft:" <> name, ticks, amplifier}, _by, _slot) do
    rung = {ticks, min(amplifier, 255), false, true, true}

    case Vitals.apply_effect(state, EffectTypes.id(name), [rung]) do
      {:ok, _, state} -> state
      _ -> state
    end
  end

  def act(state, {:damage, amount, type}, by, _slot) do
    by = by || who(state)
    hit = %{source: DamageTypes.named(type), amount: amount, attacker: by, direct: by}
    hit = if by[:position], do: Map.put(hit, :position, by.position), else: hit
    elem(Valimc.Player.Hurt.hurt(state, hit), 1)
  end

  def act(state, {:exhaustion, amount}, _by, _slot),
    do: Vitals.apply_effect_action(state, {:exhaust, amount})

  def act(state, {:item_damage, n}, _by, slot) do
    index = Keyword.fetch!(@slots, slot) || 36 + state.inventory.selected
    if Inventory.get(state.inventory, index), do: wear(state, index, n), else: state
  end

  # `ApplyEntityImpulse`: along the look, sent to the player alone.
  def act(%{player: player} = state, {:impulse, direction, scale, magnitude}, _by, _slot) do
    {dx, dy, dz} = Spear.impulse(direction, scale, magnitude, player.pitch, player.yaw)
    {x, y, z} = Kinetics.velocity(player)
    velocity = {x + dx, y + dy, z + dz}

    if Map.has_key?(player, :motion) and Kinetics.admissible?(player, velocity) do
      player = %{player | motion: %{player.motion | velocity: velocity}}
      state = %{state | player: Impulse.extend(player, 10)}
      motion = Valimc.Protocol.EntityPackets.motion(player.entity_id, velocity)
      Valimc.Protocol.Codec.send_packets(state, [motion])
      state
    else
      state
    end
  end

  # (`location_action/3`'s, which only a change of place gives.)
  def act(state, {:add_modifier, _, _, _, _}, _by, _slot), do: state
  def act(state, {:remove_modifier, _, _}, _by, _slot), do: state

  def act(state, action, by, _slot) do
    who = who(state)
    tell(state, {:enchanted, who, who.position, action, by || who})
  end

  # `action` on the one who hit the player, of an item of `by` (nil: the player's own).
  defp on(state, whom, action, by \\ nil)

  defp on(%{player: %{uuid: uuid}} = state, %{uuid: uuid}, action, by),
    do: act(state, action, by)

  defp on(state, whom, action, by),
    do: tell(state, {:enchanted, whom, action, by || who(state)})

  # To the section the player is in, after this callback.
  defp tell(%{player: %{x: x, z: z, dimension: dimension}} = state, message) do
    with {:ok, {pid, epoch}} <-
           World.existing_owner(Grid.section(dimension, Grid.chunk_key(x, z))),
         do: send(pid, {:resource, epoch, message})

    state
  end

  defp attributes(state),
    do: Valimc.Player.OwnAttributes.worn(state)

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
