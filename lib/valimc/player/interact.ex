defmodule Valimc.Player.Interact do
  @moduledoc """
  `interact` (`handleInteract`, `Player.interactOn`) on a body in reach that
  this group owns (VMC-042a): a name tag with a custom name names a living
  mob and makes it persistent (`NameTagItem.interactLivingEntity`), used up
  unless the player has infinite materials, and the arm swings. Any other
  held item (or none) goes to the owner (VMC-043c,
  `Valimc.Entity.Animals.Interaction`: feeding, milking, shearing, stew,
  dyeing), whose answer says how the held stack changes (used up, filled
  as a bucket fills, or worn as a tool wears), whether the server swings
  the arm, and a sound the others hear of the player's own use. A lead's
  use on a mob or a fence knot (VMC-043c3, `Valimc.Entity.Leashes`) goes to
  the owner the same way. A boat or raft is got on (`Valimc.Player.Riding`),
  its chest opened (`Valimc.Player.Cargo`); a horse that let the player up is
  got on too (VMC-046c2).
  """
  alias Valimc.Living.Durability
  alias Valimc.Menus.Inventory
  alias Valimc.Entity.{Boat, Cart, Hanging, Leashes, Vehicle}
  alias Valimc.Player.Advancements.Events

  alias Valimc.Player.{
    Attack,
    Buckets,
    Cargo,
    CreativeInventory,
    Input,
    Movement,
    Noise,
    Riding,
    Statistics
  }

  alias Valimc.Protocol.{CombatPackets, EntityPackets, ItemTypes, PackedVelocity, Packets, Wire}
  alias Valimc.World.Region

  @name_tag ItemTypes.id("name_tag")
  @shears ItemTypes.id("shears")
  @lighters [ItemTypes.id("flint_and_steel"), ItemTypes.id("fire_charge")]
  @no_tnt "block.minecraft.tnt.disabled"
  # `LivingEntity.breakItem`'s entity events (the hand's item broke).
  @breaks %{main: 47, off: 48}

  def interact(state, payload) do
    {id, rest} = Wire.take_varint(payload)
    {hand, rest} = Wire.take_varint(rest)
    {:ok, {_, height, _}, rest} = PackedVelocity.take(rest)
    <<sneaking, rest::binary>> = rest
    true = sneaking in 0..1 and rest == <<>>
    hand = if hand == 1, do: :off, else: :main

    with true <- state.life_stage == :alive,
         true <- Input.loaded?(state.player.input),
         {:ok, %{kind: kind} = view, owner} when kind in [:mob, :object] <-
           Attack.target(state, id) do
      spectator = state.player.game_mode.current == :spectator
      stack = Inventory.held(state.inventory, hand)
      sneaking = sneaking == 1

      cond do
        # It only looks into what has a menu (`interactOn`).
        spectator ->
          if Vehicle.slots(view.type) > 0, do: Cargo.open(state, owner, view.uuid), else: state

        kind == :object and view.type == "minecraft:leash_knot" ->
          knot(state, hand, stack, view, owner, sneaking)

        # A boat takes its rider whatever it holds (VMC-046a2).
        kind == :object and Boat.boat?(view.type) ->
          boat(state, hand, stack, view, owner, sneaking)

        kind == :object and Cart.cart?(view.type) ->
          cart(state, hand, stack, view, owner, sneaking)

        # A cushion is sat on, by one at a time (VMC-034r).
        view.type == "minecraft:cushion" ->
          if sneaking, do: state, else: sit(state, hand, stack, view, owner)

        Hanging.frame?(view.type) ->
          frame(state, hand, stack, view, owner)

        # An interaction notes who (VMC-051c3); it takes nothing.
        view.type == "minecraft:interaction" ->
          with {:ok, _} <-
                 Region.touch_entity(owner, view.uuid, :interaction, state.player.uuid),
               do: used(state, stack, view)

          state

        kind == :object ->
          state

        (name = name_tag(stack)) != nil ->
          name(state, hand, stack, view, owner, name)

        true ->
          use(state, hand, stack, view, owner, {sneaking, height})
      end
    else
      _ -> state
    end
  end

  # Leads come first (VMC-097b), asked for only where one may be had, tied or
  # let go; then a chest boat opens to who sneaks or finds it full (VMC-046a3).
  defp boat(state, hand, stack, view, owner, sneaking) do
    reply =
      if sneaking or Leashes.tool(stack) != nil or
           view[:led_by] == state.player.entity_id,
         do: Region.interact_boat(owner, view.uuid, request(state, stack, sneaking)),
         else: :pass

    case reply do
      {:ok, _} -> answer(state, hand, stack, view, reply)
      _ -> board(state, view, owner, sneaking)
    end
  end

  defp board(state, view, owner, sneaking) do
    case if(sneaking, do: :full, else: Riding.board(state, view, owner)) do
      :full ->
        if Boat.chest?(view.type), do: Cargo.open(state, owner, view.uuid), else: state

      state ->
        state
    end
  end

  defp sit(state, hand, stack, view, owner) do
    case Riding.board(state, view, owner) do
      %{player: %{vehicle: %{uuid: uuid}}} = seated when uuid == view.uuid and seated != state ->
        used(seated, stack, view)
        swing(seated, hand)

      :full ->
        state

      state ->
        state
    end
  end

  # An item frame takes one of the held item, or turns what it holds
  # (VMC-051c1). The client swings by itself.
  defp frame(state, hand, stack, view, owner) do
    case Region.use_frame(owner, view.uuid, stack) do
      {:ok, taken} ->
        used(state, stack, view)
        if taken, do: use_up(state, hand, stack, 1), else: state

      _ ->
        state
    end
  end

  # `player_interacted_with_entity` of what is no mob.
  defp used(state, stack, %{type: type, at: {x, y, z}}) do
    entity = %{type: type, entity: %{x: x, y: y, z: z}, body: %{type: type}}
    entity = Events.mob(entity, state.player.dimension)
    Events.interacted(state.player.uuid, stack, entity, entity, [])
  end

  # A minecart opens, takes fuel, or takes its rider unless it sneaks
  # (VMC-046b2).
  defp cart(state, hand, stack, view, owner, sneaking) do
    cond do
      Cart.slots(view.type) > 0 ->
        Cargo.open(state, owner, view.uuid)

      Cart.seats(view.type) > 0 ->
        with false <- sneaking,
             %{} = state <- Riding.board(state, view, owner) do
          state
        else
          _ -> state
        end

      # A command block's screen is its client's own.
      view.type != "minecraft:furnace_minecart" ->
        state

      true ->
        %{x: x, y: y, z: z} = state.player

        case Region.ride(owner, view.uuid, {:fuel, stack, {x, y, z}}) do
          :ok -> use_up(state, hand, stack, 1)
          _ -> state
        end
    end
  end

  defp name_tag(%{item_id: @name_tag} = stack) do
    if not MapSet.member?(stack.removed, "minecraft:custom_name"),
      do: stack.components["minecraft:custom_name"]
  end

  defp name_tag(_stack), do: nil

  defp name(state, hand, stack, view, owner, name) do
    case Region.name_entity(owner, view.uuid, name) do
      :ok ->
        Noise.make_near(state.player, :entity_interact, view.at)
        swing(state, hand) |> use_up(hand, stack, 1)

      _ ->
        state
    end
  end

  defp use(state, hand, stack, view, owner, {sneaking, height}) do
    request =
      request(state, stack, sneaking)
      |> Map.merge(%{hand: hand, height: height * 1.0})
      |> Map.put(:hero, hero(state.player.living.effects))

    case Region.interact_entity(owner, view.uuid, request) do
      # A merchant trades (VMC-044b2): its menu opens.
      {:ok, %{merchant: trade} = reply} ->
        if hand == :main, do: Statistics.award(state.player.uuid, :talked_to_villager)

        state
        |> answer(hand, stack, view, {:ok, Map.delete(reply, :merchant)})
        |> Valimc.Player.Merchant.open(owner, trade)

      # A horse takes the player up, turned as it is (`doPlayerRide`).
      {:ok, %{ride: true}} = reply ->
        state = answer(state, hand, stack, view, reply)

        case Riding.board(state, view, owner) do
          :full -> state
          state -> state
        end

      # Or it opens what it wears and carries (`openCustomInventoryScreen`).
      {:ok, %{open: true}} = reply ->
        state |> answer(hand, stack, view, reply) |> Cargo.open(owner, view.uuid)

      reply ->
        answer(state, hand, stack, view, reply)
    end
  end

  # A fence knot (VMC-043c3): the player's mobs move to it or from it.
  defp knot(state, hand, stack, view, owner, sneaking) do
    answer(
      state,
      hand,
      stack,
      view,
      Region.interact_knot(owner, view.uuid, request(state, stack, sneaking))
    )
  end

  # The player as an interaction sees it: its item, infinite materials, and
  # its body as a lead's holder (VMC-043c3).
  defp request(state, stack, sneaking) do
    player = state.player
    pose = Map.get(player, :pose, :standing)
    {:ok, dimensions} = Valimc.Data.PlayerPose.dimensions(pose)

    %{
      item: stack,
      infinite: state.inventory.infinite_materials,
      player: player.uuid,
      sneaking: sneaking,
      # Who kills a parrot with a cookie (VMC-043h).
      by: Valimc.Player.Attack.attacker(state, Inventory.held(state.inventory, :main)),
      holder: %{
        id: player.entity_id,
        x: player.x * 1.0,
        y: player.y * 1.0,
        z: player.z * 1.0,
        width: dimensions["width"] * 1.0,
        height: dimensions["height"] * 1.0
      }
    }
  end

  # Hero of the Village's amplifier, for a merchant's prices (VMC-044b3).
  @hero Valimc.Data.EffectTypes.id("hero_of_the_village")
  defp hero(effects) do
    case effects[@hero] do
      [{_ticks, amplifier, _, _, _} | _] -> amplifier
      _ -> nil
    end
  end

  defp answer(state, hand, stack, view, reply) do
    case reply do
      {:ok, %{hand: change, swing: swing, others: others} = done} ->
        if shears?(stack) and match?({:wear, _}, change),
          do: Noise.make_near(state.player, :shear, view.at)

        Noise.make_near(state.player, Map.get(done, :noise, :entity_interact), view.at)
        state = if swing, do: swing(state, hand), else: state
        state = others(state, others, view)
        if view.type == "minecraft:sulfur_cube", do: lit(state, stack, change)
        hand(state, hand, stack, change)

      # A cube that holds TNT, which does not explode (VMC-043m6).
      :refused ->
        Valimc.Protocol.Codec.send_packets(state, [
          Packets.overlay(Valimc.Text.translatable(@no_tnt))
        ])

        state

      _ ->
        state
    end
  end

  # Lighting a cube is the item's use (`Stats.ITEM_USED`).
  defp lit(state, %{item_id: item} = stack, change)
       when item in @lighters and elem(change, 0) in [:wear, :use],
       do: Statistics.used(state, stack)

  defp lit(_state, _stack, _change), do: :ok

  defp shears?(stack), do: stack != nil and stack.item_id == @shears

  # A sound of the player's own use the others hear, at the player or the animal.
  defp others(state, nil, _view), do: state

  defp others(state, {sound, source, volume, pitch, at}, view) do
    position =
      case at do
        :player -> {state.player.x, state.player.y, state.player.z}
        :animal -> view.at
      end

    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    packet = CombatPackets.sound(sound, source, position, volume, pitch, seed)
    Movement.broadcast_player_packet(state, packet)
    state
  end

  defp hand(state, _hand, _stack, :keep), do: state
  defp hand(state, hand, stack, {:use, n}), do: use_up(state, hand, stack, n)
  # `setItemInHand`: an armour stand's stack for the player's (VMC-051c2).
  defp hand(state, hand, _stack, {:set, new}), do: put(state, hand, new)

  # `player.addItem`, as an allay hands back what it held (VMC-043l2).
  defp hand(state, _hand, _stack, {:give, new}), do: Valimc.Player.Hand.give(state, new)

  defp hand(state, hand, stack, {:fill, new}),
    do:
      CreativeInventory.resync_inventory(%{
        state
        | inventory: Buckets.filled(state.inventory, hand, stack, new)
      })

  defp hand(state, hand, stack, {:capture, new}) do
    Valimc.Player.Advancements.trigger(state.player.uuid, :filled_bucket, %{item: new})
    {inventory, left} = Buckets.captured(state.inventory, hand, stack, new)
    {:ok, state} = Valimc.Player.Items.drop(state, inventory, if(left, do: [left], else: []))
    CreativeInventory.resync_inventory(state)
  end

  # `hurtAndBreak`: the tool wears; broken, it goes with its sound and event.
  defp hand(state, hand, stack, {:wear, n}) do
    {after_wear, broken} = Durability.hurt_and_break(stack, n, state.inventory.infinite_materials)
    state = put(state, hand, after_wear)
    Statistics.broke(state, broken)

    if broken do
      %{x: x, y: y, z: z} = state.player
      <<seed::signed-64>> = :crypto.strong_rand_bytes(8)

      sound =
        CombatPackets.sound("minecraft:entity.item.break", "player", {x, y, z}, 1.0, 1.0, seed)

      event = EntityPackets.entity_event(state.player.entity_id, @breaks[hand])
      Movement.broadcast_player_packet(state, sound)
      Movement.broadcast_player_packet(state, event)
      Valimc.Protocol.Codec.send_packets(state, [sound, event])
    else
      state
    end
  end

  defp swing(state, hand), do: Valimc.Player.Swing.used(state, hand)

  # `itemStack.shrink(n)`, which a player with infinite materials gets back.
  defp use_up(%{inventory: %{infinite_materials: true}} = state, _hand, _stack, _n), do: state

  defp use_up(state, hand, stack, n) do
    put(state, hand, if(stack.count > n, do: %{stack | count: stack.count - n}))
  end

  defp put(state, hand, stack) do
    slot = if hand == :main, do: 36 + state.inventory.selected, else: 45

    CreativeInventory.resync_inventory(%{
      state
      | inventory: Inventory.put(state.inventory, slot, stack)
    })
  end
end
