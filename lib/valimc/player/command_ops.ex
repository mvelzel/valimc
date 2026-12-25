defmodule Valimc.Player.CommandOps do
  @moduledoc """
  Command effects on one player, run by that player's session (VMC-053b):
  game mode, teleport, items, effects, experience and `/kill`. Every target,
  the command's own player too, gets them through a bounded call from the
  command's job (`Valimc.Commands.Remote`), so feedback reports what the
  target did.
  """
  alias Valimc.Entity.Tags
  alias Valimc.Menus.Inventory
  alias Valimc.Player.Experience
  alias Valimc.Living.{Effects, Health}

  alias Valimc.Player.{
    Advancements,
    CreativeInventory,
    GameModes,
    ItemUse,
    RecipeBook,
    Spyglass,
    Statistics,
    Teleports,
    Vitals
  }

  alias Valimc.Protocol.{ItemStack, Packets}
  import Valimc.Protocol.Codec, only: [send_packets: 2]
  import Kernel, except: [apply: 2]

  def apply(state, {:game_mode, mode, notice}) do
    case GameModes.set(state, mode) do
      {:changed, state} ->
        if notice, do: send_packets(state, [Packets.chat(notice)])
        {:changed, state}

      unchanged ->
        unchanged
    end
  end

  # `/advancement` and the `advancements` selector option (VMC-052c).
  def apply(state, {:advancements, action, ids, criterion}),
    do: Advancements.command(state, action, ids, criterion)

  def apply(state, {:advancements?, expected}),
    do: {Advancements.matches?(state, expected), state}

  # What a predicate asks of a player (`PlayerPredicate`, VMC-053r4b): the counts of
  # statistics by key, and whether recipes are known and advancements as expected.
  def apply(state, {:player_facts, statistics, %{recipes: recipes, advancements: asked}}) do
    known = RecipeBook.known(state)

    as_asked =
      Enum.all?(recipes, fn {name, expected} -> MapSet.member?(known, name) == expected end) and
        Advancements.matches?(state, asked)

    counts = Statistics.counts(state)
    {{for({type, id} <- statistics, do: get_in(counts, [type, id]) || 0), as_asked}, state}
  end

  # The uuid of the entity the player looks at, or nil.
  def apply(state, :looking_at), do: {Spyglass.looking_at(state.player), state}

  # `/recipe` (VMC-008a): how many of the recipes' displays came or went.
  def apply(state, {:recipes, :give, names}), do: RecipeBook.give(state, names)
  def apply(state, {:recipes, :take, names}), do: RecipeBook.forget(state, names)

  # `/data get`, `nbt=` and `nbt` text (VMC-053q1).
  def apply(state, :read_data), do: {Valimc.Player.PlayerTag.read(state), state}

  # `/tag`: whether it changed.
  def apply(state, {:tag, {action, tag}}) do
    tags = Map.get(state.player, :tags, [])

    case if(action == :add, do: Tags.add(tags, tag), else: Tags.remove(tags, tag)) do
      nil ->
        {false, state}

      tags ->
        player = Map.put(state.player, :tags, tags)
        Valimc.Player.PlayerList.update(state.connection, player)
        {true, %{state | player: player}}
    end
  end

  # `/ride` (VMC-053q3): a mount's vehicle, or nil to get off.
  def apply(state, {:ride, nil}) do
    state = Valimc.Player.Riding.get_off(state)
    {Map.get(state.player, :vehicle) == nil, state}
  end

  def apply(state, {:ride, vehicle}), do: {true, Valimc.Player.Riding.mount(state, vehicle)}

  # `/damage` (VMC-053q4), answered as a body's owner does.
  def apply(state, {:hurt, hit}) do
    {result, state} = Valimc.Player.Hurt.hurt(state, hit)
    {{:ok, %{hurt: result in [:hurt, :dead]}}, state}
  end

  # `/enchant`: the held item as `fun` changes it (`Region.change_entity_slot/4`).
  def apply(state, {:change_held, fun}) do
    slot = 36 + state.inventory.selected

    with {:ok, stack, reply} <- fun.(Inventory.get(state.inventory, slot)) do
      {:ok, inventory} = Inventory.creative(state.inventory, slot, stack)
      state = CreativeInventory.resync_inventory(%{state | inventory: inventory})
      {{:ok, reply}, ItemUse.publish_equipment(state)}
    else
      refused -> {refused, state}
    end
  end

  # `/attribute` (VMC-053q6), answered as a mob's owner does.
  def apply(state, {:attribute, name, op}),
    do: Valimc.Player.OwnAttributes.run(state, name, op)

  # `/waypoint modify` (VMC-097g).
  def apply(state, {:waypoint_icon, change}),
    do: {{:ok, nil}, Valimc.Player.Waypoint.change_icon(state, change)}

  # `/spectate`: false unless the player is a spectator.
  def apply(state, {:spectate, target}) do
    if state.player.game_mode.current == :spectator,
      do: {true, Valimc.Player.Camera.set(state, target)},
      else: {false, state}
  end

  # `/rotate`: the player's view turns, and its client is told how.
  def apply(state, {:rotate, %{rotation: {yaw, pitch}, shown: shown}}) do
    player = %{state.player | yaw: yaw * 1.0, pitch: pitch * 1.0}
    Valimc.Player.PlayerList.update(state.connection, player)
    send_packets(state, [Valimc.Player.Packets.turn(shown)])
    {:ok, %{state | player: player}}
  end

  # `/swing`: the player sees its own arm too.
  def apply(state, {:swing, hand, type, duration}) do
    packet =
      Valimc.Protocol.EntityPackets.swing(state.player.entity_id, hand, type, duration)

    Valimc.Player.Movement.broadcast_player_packet(state, packet)
    send_packets(state, [packet])
    {:ok, state}
  end

  # `/spawnpoint`: a forced point, set without a word.
  def apply(state, {:respawn_point, point}),
    do: {:ok, Valimc.Player.RespawnPoint.set(state, point, false)}

  def apply(state, {:teleport, pose}), do: {:ok, Teleports.apply(state, pose)}

  def apply(state, {:give, stack, count}) do
    max = ItemStack.max_stack_size(stack)

    {inventory, drops} =
      Stream.unfold(count, fn
        0 -> nil
        left -> {min(max, left), left - min(max, left)}
      end)
      |> Enum.reduce({state.inventory, []}, fn n, {inventory, drops} ->
        {:ok, inventory, remainder, _} = Inventory.pickup_stack(inventory, %{stack | count: n})
        {inventory, if(remainder, do: [remainder | drops], else: drops)}
      end)

    # The overflow is thrown from the eyes (vanilla's `Player.drop`).
    state =
      case Valimc.Player.Items.drop(state, inventory, Enum.reverse(drops)) do
        {:ok, state} -> state
        :error -> %{state | inventory: inventory}
      end

    {:ok, state |> CreativeInventory.resync_inventory() |> ItemUse.publish_equipment()}
  end

  # The player's slots (VMC-053q5: `/item`, `/loot replace`, `/execute if items`).
  def apply(state, {:slots, operation}), do: Valimc.Player.Slots.run(state, operation)

  # `/loot give` (`Inventory.add`): whether each stack fitted whole; what did not
  # is gone.
  def apply(state, {:add_items, stacks}) do
    {added, inventory} =
      Enum.map_reduce(stacks, state.inventory, fn stack, inventory ->
        {:ok, inventory, _left, added} = Inventory.pickup_stack(inventory, stack)
        {added, inventory}
      end)

    state = %{state | inventory: inventory}
    {added, state |> CreativeInventory.resync_inventory() |> ItemUse.publish_equipment()}
  end

  def apply(state, {:clear, predicate, max_count}) do
    counting = max_count == 0
    # Vanilla order: hotbar, main, armour feet to head, offhand, crafting grid.
    slots = Enum.to_list(36..44) ++ Enum.to_list(9..35) ++ [8, 7, 6, 5, 45, 1, 2, 3, 4]

    {inventory, total} =
      Enum.reduce(slots, {state.inventory, 0}, fn slot, {inventory, total} ->
        case Inventory.get(inventory, slot) do
          %ItemStack{} = stack ->
            if predicate.(stack) do
              if counting do
                {inventory, total + stack.count}
              else
                taken = take(stack.count, max_count, total)

                rest =
                  if taken == stack.count, do: nil, else: %{stack | count: stack.count - taken}

                {:ok, inventory} = Inventory.creative(inventory, slot, rest)
                {inventory, total + taken}
              end
            else
              {inventory, total}
            end

          nil ->
            {inventory, total}
        end
      end)

    {inventory, total} =
      case inventory.carried do
        %ItemStack{} = stack ->
          cond do
            not predicate.(stack) ->
              {inventory, total}

            counting ->
              {inventory, total + stack.count}

            true ->
              taken = take(stack.count, max_count, total)
              rest = if taken == stack.count, do: nil, else: %{stack | count: stack.count - taken}
              {%{inventory | carried: rest}, total + taken}
          end

        nil ->
          {inventory, total}
      end

    state =
      if counting or total == 0,
        do: state,
        else:
          %{state | inventory: inventory}
          |> CreativeInventory.resync_inventory()
          |> ItemUse.publish_equipment()

    {total, state}
  end

  def apply(state, {:effect, id, incoming}) do
    if state.life_stage != :alive do
      {false, state}
    else
      case Vitals.apply_effect(state, id, incoming) do
        {:ok, changed, state} -> {changed, state}
        {:error, _} -> {false, state}
      end
    end
  end

  def apply(state, :clear_effects) do
    Enum.reduce(Map.keys(state.player.living.effects), {false, state}, fn id, {changed, state} ->
      {removed, state} = apply(state, {:effect, id, :remove})
      {changed or removed, state}
    end)
  end

  def apply(state, {:experience, operation}) do
    xp = state.player.progression.experience

    {reply, next} =
      case operation do
        {:add, amount, :points} ->
          {:ok, Experience.add_points(xp, amount)}

        {:add, amount, :levels} ->
          {:ok, Experience.add_levels(xp, amount)}

        {:set, amount, :levels} ->
          {true, Experience.set_levels(xp, amount)}

        {:set, amount, :points} ->
          case Experience.set_points(xp, amount) do
            {:ok, next} -> {true, next}
            :error -> {false, xp}
          end

        {:query, :points} ->
          {Experience.points(xp), xp}

        {:query, :levels} ->
          {xp.level, xp}
      end

    if next == xp do
      {reply, state}
    else
      player = %{state.player | progression: %{state.player.progression | experience: next}}
      Valimc.Player.PlayerList.update(state.connection, player)
      send_packets(state, [Valimc.Player.Packets.experience(next)])
      state = %{state | player: player}

      state =
        case operation do
          {:add, _, by} -> Valimc.Player.Progression.chime(state, xp, by)
          _ -> state
        end

      {reply, state}
    end
  end

  def apply(state, {:post_effect, operation}),
    do: Valimc.Player.PostEffects.apply(state, operation)

  def apply(state, :kill) do
    case Health.hurt_window(state.player.living.health, 3.4028234663852886e38, true) do
      {:ok, selected} ->
        {_result, state} = Vitals.apply_damage(state, selected, :generic_kill)
        {:ok, state}

      _ ->
        {:ok, state}
    end
  end

  defp take(count, max_count, _total) when max_count < 0, do: count
  defp take(count, max_count, total), do: min(count, max(max_count - total, 0))

  @doc "A fresh effect rung for `/effect give`."
  def rung(ticks, amplifier, hide),
    do: Effects.new(ticks, amplifier, false, not hide, not hide)
end
