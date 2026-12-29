defmodule Valimc.Player.Hand do
  @moduledoc """
  What a use of a block or of the air leaves in a player's hand (VMC-005e):
  the session's side of `Valimc.Blocks.HandUse`, and a glass bottle filled
  at water or at a dragon's breath (`BottleItem.use`).
  """
  alias Valimc.Blocks.HandUse
  alias Valimc.Data.{BlockFacts, Grid}
  alias Valimc.Living.FoodItems
  alias Valimc.Menus.Inventory

  alias Valimc.Player.{
    Buckets,
    CreativeInventory,
    Food,
    Items,
    ItemUse,
    Noise
  }

  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.World
  alias Valimc.World.{Region, Sounds}

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @bottle ItemTypes.id("glass_bottle")

  @doc "The hand and the hunger after the owner applied `use`."
  def used(state, hand, use) do
    state = if use.eat, do: eat(state), else: state

    case use.hand do
      :keep ->
        state

      :one ->
        Valimc.Player.Placement.use_one(state, hand)

      :wear ->
        Valimc.Player.Placement.wear_held(state, hand, 1)

      {:fill, stack} ->
        fill(state, hand, stack)

      {:wash, stack} ->
        settle(state, Buckets.captured(state.inventory, hand, held(state, hand), stack))

      {:become, stack} ->
        settle(state, {Inventory.put(state.inventory, slot(state, hand), stack), nil})

      {:give, stack} ->
        give(state, stack)

      {:spend, stack} ->
        spend(state, hand, stack)
    end
  end

  # One of the held stack becomes `stack`, for a creative player too (a
  # hive's honey, `BeehiveBlock.useItemOn`).
  defp spend(%{inventory: %{infinite_materials: infinite} = inventory} = state, hand, stack) do
    paying = %{inventory | infinite_materials: false}
    {next, rest} = Buckets.captured(paying, hand, held(state, hand), stack)
    settle(state, {%{next | infinite_materials: infinite}, rest})
  end

  # `FoodData.eat(2, 0.1F)`: a slice of cake.
  defp eat(state) do
    player = %{state.player | food: Food.eat(state.player.food, 2, 0.1)}
    Valimc.Player.PlayerList.update(state.connection, player)
    send_packets(state, [Valimc.Player.Packets.health(player.living.health, player.food)])
    %{state | player: player}
  end

  @doc """
  One of the held stack becomes `new` (`ItemUtils.createFilledResult`): a
  creative player keeps the stack and gains `new` once, and what finds no
  room drops.
  """
  def fill(state, hand, new) do
    stack = held(state, hand)

    if state.inventory.infinite_materials,
      do: settle(state, {Buckets.filled(state.inventory, hand, stack, new), nil}),
      else: settle(state, Buckets.captured(state.inventory, hand, stack, new))
  end

  @doc "Use up one of the held stack, which leaves its `use_remainder`; a creative player keeps it."
  def consume(state, hand) do
    left = FoodItems.properties(held(state, hand)).remainder
    {:ok, inventory, rest} = Inventory.consume_hand(state.inventory, hand, left)
    settle(state, {inventory, List.first(rest)})
  end

  @doc "`stack` for the player (`addItem`, else `drop`)."
  def give(state, stack) do
    case Inventory.pickup_stack(state.inventory, stack) do
      {:ok, inventory, rest, _} -> settle(state, {inventory, rest})
      _ -> state
    end
  end

  defp settle(state, {inventory, rest}) do
    inventory = Inventory.cancel_drag(inventory)

    state =
      with %{} <- rest, {:ok, state} <- Items.drop(state, inventory, [rest]) do
        state
      else
        _ -> %{state | inventory: inventory}
      end

    state |> CreativeInventory.resync_inventory() |> ItemUse.publish_equipment()
  end

  defp held(state, hand), do: Inventory.held(state.inventory, hand)
  defp slot(state, :main), do: 36 + state.inventory.selected
  defp slot(_state, :off), do: 45

  ## Glass bottles

  @doc "Whether `stack` is a glass bottle."
  def bottle?(%ItemStack{item_id: @bottle}), do: true
  def bottle?(_), do: false

  @doc """
  `BottleItem.use`: the breath of a dragon within two blocks fills the bottle
  and shrinks its cloud, else the water source looked at does.
  """
  def bottle(state, hand) do
    cond do
      breathe(state) ->
        Noise.make(state.player, :fluid_pickup)
        filled(state, hand, "item.bottle.fill_dragonbreath", "dragon_breath", true)

      water?(state) ->
        Noise.make_at(state.player, :fluid_pickup, Buckets.aim(state.player, :empty).position)
        filled(state, hand, "item.bottle.fill", HandUse.water_bottle(), false)

      true ->
        CreativeInventory.resync_inventory(state)
    end
  end

  defp filled(state, hand, sound, item, self?) do
    state = Valimc.Player.Swing.item(state, hand, held(state, hand))
    sound(state, "minecraft:" <> sound, :neutral, self?)
    fill(state, hand, if(is_binary(item), do: ItemStack.new(item), else: item))
  end

  defp breathe(%{player: player}) do
    with {:ok, geometry} <-
           Valimc.Living.PlayerBody.geometry(player),
         {:ok, owner} <-
           World.existing_owner(
             Grid.section(player.dimension, Grid.chunk_key(player.x, player.z))
           ) do
      {x0, y0, z0, x1, y1, z1} = geometry.box
      near = {x0 - 2.0, y0 - 2.0, z0 - 2.0, x1 + 2.0, y1 + 2.0, z1 + 2.0}
      Region.breathe(owner, near) == {:ok, true}
    else
      _ -> false
    end
  end

  defp water?(%{player: player}) do
    with %{miss: false, position: position} <- Buckets.aim(player, :empty),
         true <- Valimc.Admin.Protection.may_interact?(player.uuid, position) do
      BlockFacts.fluid(Buckets.block_at(player.dimension, position)).kind == :water
    else
      _ -> false
    end
  end

  @doc """
  A sound of the player's own (`Player.playSound`): the others near hear it,
  and the player too when its client does not play it (`self?`).
  """
  def sound(state, name, source, self?) do
    at = {state.player.x, state.player.y, state.player.z}
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    heard(state, Sounds.packet(name, source, at, seed), self?)
  end

  @doc "`sound/4` that follows the player (`Level.playSound(except, player, ...)`)."
  def sound_from(state, name, source, self?) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    heard(state, Sounds.packet_from(name, source, state.player.entity_id, seed), self?)
  end

  defp heard(state, packet, self?) do
    Valimc.Player.Movement.broadcast_player_packet(state, packet)
    if self?, do: send_packets(state, [packet])
    :ok
  end
end
