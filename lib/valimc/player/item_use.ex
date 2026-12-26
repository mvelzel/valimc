defmodule Valimc.Player.ItemUse do
  @moduledoc "Held-item use inside the connection: start, ticks, completion effects and equipment publication (VMC-069)."

  alias Valimc.Protocol.{ItemTypes, Packets, PotionContents, UseItem}

  alias Valimc.Player.Vitals

  import Bitwise, only: [&&&: 2, |||: 2]

  import Valimc.Protocol.Codec,
    only: [send_packets: 2, reject: 2]

  alias Valimc.Living.Effects

  alias Valimc.Living.FoodItems
  alias Valimc.Menus.Inventory

  alias Valimc.Player.{
    ConsumeEffects,
    Eating,
    Equipment,
    Input,
    Noise,
    PlayerList,
    Spyglass,
    Statistics,
    Use
  }

  def use_item(state, payload) do
    case UseItem.decode(payload) do
      {:ok, request} ->
        if Input.loaded?(state.player.input) do
          send_packets(state, [Packets.ack(request.sequence)])
          # Native requests supply wrapped viewing angles before attempting use.
          player = %{
            state.player
            | yaw: wrap_angle(request.yaw),
              pitch: wrap_angle(request.pitch)
          }

          PlayerList.update(state.connection, player)
          state = %{state | player: player}
          stack = Inventory.held(state.inventory, request.hand)

          cond do
            # `ServerPlayerGameMode.useItem`: nothing while it cools down.
            Valimc.Player.Cooldowns.active?(state, stack) ->
              state

            # Lily pads and frogspawn place on the water looked at (VMC-029d).
            stack != nil and Valimc.Blocks.Placement.on_water?(stack.item_id) and
                state.active_use == nil ->
              Valimc.Player.Placement.place_on_water(state, request.hand, request.sequence)

            true ->
              begin_item_use(state, request.hand)
          end
        else
          state
        end

      {:error, _} ->
        reject(state, "Invalid item use request")
    end
  end

  def wrap_angle(value) do
    value = :math.fmod(value, 360.0)

    cond do
      value >= 180.0 -> value - 360.0
      value < -180.0 -> value + 360.0
      true -> value
    end
  end

  def begin_item_use(%{active_use: %Use{}} = state, _), do: state
  def begin_item_use(%{player: %{game_mode: %{current: :spectator}}} = state, _), do: state

  def begin_item_use(state, hand) do
    state = publish_equipment(state)
    stack = Inventory.held(state.inventory, hand)
    props = if stack, do: FoodItems.properties(stack)

    cond do
      Valimc.Player.Buckets.bucket?(stack) ->
        Valimc.Player.Buckets.use(state, hand)

      Valimc.Player.Boats.handles?(stack) ->
        Valimc.Player.Boats.place(state, hand, stack)

      # A spawn egg at a fluid (VMC-043f).
      Valimc.Player.SpawnEggs.egg?(stack) ->
        if Valimc.Player.SpawnEggs.use(state, stack) do
          state
          |> Valimc.Player.Swing.item(hand, stack)
          |> Valimc.Player.Placement.use_one(hand)
        else
          Valimc.Player.CreativeInventory.resync_inventory(state)
        end

      # Throws, bows and crossbows (VMC-037o).
      Valimc.Player.Projectiles.handles?(stack) ->
        Valimc.Player.Projectiles.use(state, hand, stack)

      # A fishing rod casts and reels in (VMC-034q).
      Valimc.Player.Fishing.rod?(stack) ->
        Valimc.Player.Fishing.use(state, hand, stack)

      # A carrot or fungus on a stick spurs on who it steers (VMC-046d1).
      Valimc.Player.Riding.stick?(stack) ->
        Valimc.Player.Riding.spur(state, hand, stack)

      # A firework rocket pushes a glider (VMC-046e).
      Valimc.Player.Gliding.rocket?(stack) ->
        Valimc.Player.Gliding.launch(state, hand, stack)

      # A spear is raised to charge (VMC-037q).
      Valimc.Living.Weapons.kinetic(stack) != nil ->
        Valimc.Player.Spear.raise(state, hand, stack)

      # A bundle drops its contents while used (VMC-004b9).
      Valimc.Player.Bundles.handles?(stack) ->
        state = %{state | active_use: Valimc.Player.Bundles.use(stack, hand)}
        publish_item_use(state, Use.start_flags(state.player.use_flags, hand))

      # A spyglass (VMC-005e).
      Spyglass.spyglass?(stack) ->
        Spyglass.use(state, hand, stack)

      # A goat horn sounds (VMC-043k2).
      Valimc.Player.Horns.horn?(stack) ->
        Valimc.Player.Horns.use(state, hand, stack)

      # Glass bottles fill (VMC-005e).
      Valimc.Player.Hand.bottle?(stack) ->
        Valimc.Player.Hand.bottle(state, hand)

      # An empty map becomes one of this place (VMC-051d1).
      Valimc.Player.Maps.empty?(stack) ->
        Valimc.Player.Maps.create(state, hand)

      # Armour goes on (VMC-005e), unless the item is eaten first.
      (props == nil or props.consumable == nil) and Valimc.Player.Wearing.swaps(stack) != nil ->
        Valimc.Player.Wearing.swap(state, hand, stack, Valimc.Player.Wearing.swaps(stack))

      # Books open (VMC-051b).
      Valimc.Player.Books.handles?(stack) ->
        Valimc.Player.Books.use(state, hand)

      # A knowledge book teaches its recipes (VMC-053r5).
      Valimc.Player.KnowledgeBook.book?(stack) ->
        Valimc.Player.KnowledgeBook.use(state, hand, stack)

      # A shield is raised for as long as the client holds use (VMC-037n).
      Valimc.Living.Weapons.blocks_attacks(stack) != nil ->
        state = %{state | active_use: Use.blocking(stack, hand)}
        publish_item_use(state, Use.start_flags(state.player.use_flags, hand))

      true ->
        begin_food_use(state, hand, stack, props)
    end
  end

  defp begin_food_use(state, hand, stack, props) do
    if props && match?({:ok, _}, item_use_effects(stack, props)) &&
         FoodItems.eligible?(props, state.player.food, state.player.abilities) do
      use = Use.new(stack, hand, props)
      state = %{state | active_use: use}

      if use.remaining == 0,
        do: complete_item_use(state, false),
        else: publish_item_use(state, Use.start_flags(state.player.use_flags, hand))
    else
      Valimc.Player.CreativeInventory.resync_inventory(state)
    end
  end

  @bad_omen Valimc.Data.EffectTypes.id("bad_omen")
  @chorus ItemTypes.id("minecraft:chorus_fruit")
  @stew "minecraft:suspicious_stew_effects"
  @amplifier "minecraft:ominous_bottle_amplifier"

  @doc """
  What consuming `stack` does: what each of its contents does
  (`ConsumableListener`), then a stock item's consume effects.
  """
  def item_use_effects(_stack, %{consumable: nil}), do: :unsupported

  def item_use_effects(stack, props) do
    parts = Enum.map(props.other_listeners, &listener(&1, stack))

    case parts ++ stock_effects(stack, %{props | other_listeners: []}) do
      [] -> {:ok, []}
      [one] -> one
      parts -> if :unsupported in parts, do: :unsupported, else: {:ok, {:each, each(parts)}}
    end
  end

  defp each(parts), do: Enum.map(parts, fn {:ok, part} -> part end)

  # A chorus fruit's teleport and an ominous bottle's sound follow the meal.
  defp stock_effects(stack, props) do
    cond do
      FoodItems.plain?(props) or chorus?(stack, props) or ominous?(stack, props) ->
        []

      match?({:ok, _}, Effects.removal_policy(stack, props)) ->
        {:ok, policy} = Effects.removal_policy(stack, props)
        [{:ok, {:remove, policy}}]

      true ->
        case Effects.food_policy(stack, props) do
          {:ok, callbacks} -> [{:ok, {:chance, callbacks}}]
          :unsupported -> [:unsupported]
        end
    end
  end

  # `OminousBottleAmplifier.onConsume` (VMC-044d6): Bad Omen at the bottle's
  # amplifier for 120000 ticks, hidden particles, shown icon.
  defp listener(@amplifier, stack),
    do: {:ok, [{@bad_omen, [{120_000, ominous_amplifier(stack), false, false, true}]}]}

  # `SuspiciousStewEffects.onConsume`: its flower's effects, which last, an
  # instant one too: it works every tick of them.
  defp listener(@stew, stack) do
    effects =
      for {effect, duration} <- Map.get(stack.components, @stew, []),
          do: {Valimc.Data.EffectTypes.id(effect), [{duration, 0, false, true, true}]}

    {:ok, {:lasting, effects}}
  end

  defp listener("minecraft:potion_contents", stack) do
    contents =
      case Map.fetch(stack.components, "minecraft:potion_contents") do
        {:ok, value} ->
          value

        :error ->
          bytes = ItemTypes.defaults(stack.item_id).values["minecraft:potion_contents"]
          {value, <<>>} = PotionContents.take(bytes)
          value
      end

    effects = PotionContents.effects(contents)

    if Valimc.Player.Consumption.admitted_effects?(effects),
      do: {:ok, effects},
      else: :unsupported
  end

  defp chorus?(%{item_id: @chorus}, %{consumable: consumable}),
    do: consumable == FoodItems.defaults(@chorus).consumable

  defp chorus?(_stack, _props), do: false

  # An ominous bottle whose one consume effect is the dispose sound.
  defp ominous?(stack, props) do
    stack.item_id == ominous_bottle() and
      props.consumable == FoodItems.defaults(stack.item_id).consumable
  end

  defp ominous_amplifier(stack) do
    case Map.fetch(stack.components, @amplifier) do
      {:ok, amplifier} ->
        amplifier

      :error ->
        bytes = ItemTypes.defaults(stack.item_id).values[@amplifier]
        {amplifier, <<>>} = Valimc.Protocol.Wire.take_varint(bytes)
        amplifier
    end
  end

  defp ominous_bottle, do: ItemTypes.id("minecraft:ominous_bottle")

  def resolve_item_use_effects({:each, parts}),
    do: {:each, Enum.map(parts, &resolve_item_use_effects/1)}

  def resolve_item_use_effects({:chance, callbacks}) do
    # One unbiased 24-bit native-float draw per group, in this socket owner's RNG.
    # Preflight/cancellation never draw; the accepted outcome shares the meal's save.
    draws = Enum.map(callbacks, fn _ -> (:rand.uniform(16_777_216) - 1) / 16_777_216 end)
    {:ok, effects} = Effects.food_effects(callbacks, draws)
    effects
  end

  def resolve_item_use_effects(effects), do: effects

  def publish_item_use(state, flags) do
    using_item(state, flags)
    player = %{state.player | use_flags: flags}
    PlayerList.update(state.connection, player)
    state = %{state | player: player}
    # Observers get the flag from the player's tracker (VMC-077i4).
    send_packets(state, [Valimc.Player.Packets.player_use(player)])
    state
  end

  # `startUsingItem` and `stopUsingItem`, for what listens.
  defp using_item(state, flags) do
    was = (state.player.use_flags &&& 1) != 0
    now = (flags &&& 1) != 0
    hand = if ((flags ||| state.player.use_flags) &&& 2) != 0, do: :off, else: :main

    if was != now do
      event = if now, do: :item_interact_start, else: :item_interact_finish
      Noise.use_item(state.player, Inventory.held(state.inventory, hand), event)
    end
  end

  @doc false
  def publish_equipment(state) do
    source = {state.inventory.selected, state.inventory.slots}

    if source == state.equipment_source do
      state
    else
      state = Valimc.Player.OwnAttributes.refresh(state)
      equipment = Equipment.capture(state.inventory)

      state =
        if Equipment.changes(equipment, state.player.equipment) == [] do
          %{state | equipment_source: source}
        else
          if state.equipment_source != nil and state.phase == :play,
            do: Valimc.Player.Wearing.sounds(state, state.player.equipment, equipment)

          if state.equipment_source != nil and state.phase == :play,
            do: Noise.equipped(state.player, state.player.equipment, equipment)

          player = %{state.player | equipment: equipment}
          PlayerList.update(state.connection, player)
          %{state | player: player, equipment_source: source}
        end

      attributes = Valimc.Player.OwnAttributes.worn(state)

      if attributes != state.armor_view and state.phase == :play,
        do:
          send_packets(state, [
            Valimc.Living.Packets.armor_attributes(state.player.entity_id, attributes)
          ])

      %{state | armor_view: attributes} |> Valimc.Player.Attack.publish_speed()
    end
  end

  @held_breaks %{main: 47, off: 48}
  @worn %{5 => :head, 6 => :chest, 7 => :legs, 8 => :feet, 45 => :off}
  @doc """
  What the player had in `slot` (or its inventory index) wore out
  (`onEquippedItemBroken`), if anything
  (`broken`): it counts, and every client that has the player drops its
  pieces and plays its sound, from what it still sees there. So this goes out
  before the emptied slot does.
  """
  def broke(state, nil, _slot), do: state

  def broke(state, broken, index) when is_integer(index),
    do: broke(state, broken, Map.get(@worn, index, :main))

  def broke(state, broken, slot) do
    Statistics.broke(state, broken)
    event = @held_breaks[slot] || Valimc.Living.Armor.break_event(slot)
    packet = Valimc.Protocol.EntityPackets.entity_event(state.player.entity_id, event)
    send_packets(state, [packet])
    Valimc.Player.Movement.broadcast_player_packet(state, packet)
    state
  end

  @doc "A use ends as its item asks: at its last tick or by the player's release."
  def end_item_use(%{active_use: %Use{kind: :spyglass}} = state), do: Spyglass.stop(state)
  def end_item_use(state), do: stop_item_use(state)

  @doc false
  def stop_item_use(%{active_use: nil} = state), do: state

  def stop_item_use(state),
    do: publish_item_use(%{state | active_use: nil}, Use.stop_flags(state.player.use_flags))

  def tick_item_use(%{life_stage: :alive, active_use: %Use{} = use} = state) do
    state =
      case use.kind do
        :crossbow -> Valimc.Player.Projectiles.charge(state)
        :spear -> Valimc.Player.Spear.charge(state)
        :bundle -> Valimc.Player.Bundles.use_tick(state)
        :spyglass -> Spyglass.tick(state)
        :brush -> Valimc.Player.Brushing.tick(state)
        _ -> Eating.chew(state, use, Inventory.held(state.inventory, use.hand))
      end

    use = state.active_use

    case use && Use.tick(use, Inventory.held(state.inventory, use.hand)) do
      nil -> state
      {:using, next} -> %{state | active_use: next}
      {:finish, %Use{blocking: true}} -> stop_item_use(state)
      {:finish, %Use{kind: kind}} when kind != nil -> end_item_use(state)
      {:finish, next} -> complete_item_use(%{state | active_use: next}, true)
      {:cancel, _} -> stop_item_use(state)
    end
  end

  def tick_item_use(state), do: state

  # What the meal leaves and finds no room falls before the player, or there is
  # no meal.
  defp dropping({:ok, %{rest: rest} = transition}, state) do
    case Valimc.Player.Items.drop(state, transition.inventory, rest) do
      {:ok, state} -> {:ok, transition, state}
      :error -> :refused
    end
  end

  defp dropping(refused, _state), do: refused

  def complete_item_use(state, notify) do
    use = state.active_use
    stack = Inventory.held(state.inventory, use.hand)
    props = FoodItems.properties(stack)

    with {:ok, incoming} <- item_use_effects(stack, props) do
      incoming = resolve_item_use_effects(incoming)

      case Valimc.Player.Consumption.plan(
             state.player,
             state.inventory,
             use.hand,
             props,
             incoming
           )
           |> dropping(state) do
        {:ok, transition, state} ->
          state = %{state | player: transition.player, inventory: transition.inventory}
          state = Valimc.Player.Cooldowns.used(state, stack)

          # `Consumable.onConsume`.
          Statistics.used(state, stack)
          Valimc.Player.Advancements.trigger(state.player.uuid, :consume_item, %{item: stack})
          drink = get_in(props, [:consumable, "animation"]) == "drink"
          Noise.make(state.player, if(drink, do: :drink, else: :eat))
          state = Eating.finish(state, props)
          if transition.damage != [], do: Noise.make(state.player, :entity_damage)

          # A totem in a hand outlives an instant damage drink (VMC-044d6).
          protection = transition.death && Vitals.death_protection(state, :magic)
          transition = if protection, do: %{transition | death: nil}, else: transition
          state = if protection, do: Vitals.spend_protection(state, protection), else: state
          state = if transition.death, do: Vitals.dead_state(state), else: state
          PlayerList.update(state.connection, state.player)
          if notify, do: send_packets(state, [Packets.use_item_finished(state.player.entity_id)])

          effect_packets =
            Enum.map(transition.effects, fn
              {:remove, id} ->
                Packets.remove_effect(state.player.entity_id, id)

              {:update, id, rung, new} ->
                Valimc.Living.Packets.update_effect(state.player.entity_id, id, rung, new)
            end)

          send_packets(state, effect_packets)

          # `MobEffect.onEffectAdded`: a new effect's sound (an omen's).
          for {:update, id, _, true} <- transition.effects, do: Vitals.added_sound(state, id)

          # The ominous bottle's consume effect: its dispose sound at the
          # player's block.
          if ominous?(stack, props),
            do: ConsumeEffects.sound(state, "minecraft:item.ominous_bottle.dispose")

          for {:self_magic, _} <- transition.damage do
            packet = Packets.self_magic_damage(state.player.entity_id)
            send_packets(state, [packet])
            Valimc.Player.Movement.broadcast_player_packet(state, packet)
          end

          state =
            if protection, do: Vitals.protection_effects(state, protection), else: state

          state =
            if transition.death do
              state
              |> stop_item_use()
              |> Valimc.Player.Mining.cancel_mining()
              |> Valimc.Player.Menus.close()
            else
              state
            end

          state =
            state
            |> publish_equipment()
            |> stop_item_use()
            |> Valimc.Player.Movement.publish_movement_speed()
            |> Valimc.Player.Movement.publish_absorption()
            |> Valimc.Player.Movement.publish_jump_boost()

          send_packets(state, [
            Valimc.Player.Packets.health(state.player.living.health, state.player.food),
            Valimc.Player.Packets.player_health(state.player),
            Valimc.Menus.Packets.inventory(state.inventory),
            Packets.cursor(state.inventory.carried)
          ])

          cond do
            transition.death ->
              state |> Vitals.death_notice(true, transition.death) |> Vitals.continue_life()

            chorus?(stack, props) ->
              Eating.teleport(state)

            true ->
              ConsumeEffects.apply(state, props.consumable["after"] || [])
          end

        _ ->
          state |> stop_item_use() |> Valimc.Player.CreativeInventory.resync_inventory()
      end
    else
      :unsupported ->
        state |> stop_item_use() |> Valimc.Player.CreativeInventory.resync_inventory()
    end
  end
end
