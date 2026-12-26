defmodule Valimc.Player.Fishing do
  @moduledoc """
  A fishing rod in a player's hand (VMC-034q, `FishingRodItem`): a use casts
  a hook, the next reels it in. The hook is an entity of the world's
  (`Valimc.World.Section.Fishing`), which the session knows by its uuid
  alone (`player.fishing`): one that went by itself is found missing at the
  next use, which then casts.
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{Float32, Grid}
  alias Valimc.Entity.{FishingHook, Store}
  alias Valimc.Living.{Attributes, Enchant}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Advancements, Enchantments, Items, Noise, Placement, Projectiles}
  alias Valimc.Player.Statistics
  alias Valimc.Protocol.{CombatPackets, ItemStack, ItemTypes}
  alias Valimc.World
  alias Valimc.World.Region

  @rod ItemTypes.id("fishing_rod")
  tagged(fishes(tags), do: ids(tags, "item", "fishes"))

  def rod?(%ItemStack{item_id: @rod}), do: true
  def rod?(_), do: false

  @doc "Whether the session's player has a hook out and a rod in a hand."
  def fishes?(%{player: %{fishing: hook}, inventory: inventory}) when hook != nil,
    do: rod?(Inventory.held(inventory, :main)) or rod?(Inventory.held(inventory, :off))

  def fishes?(_session), do: false

  @doc "A use of the rod `stack` in `hand`."
  def use(state, hand, stack) do
    with hook when hook != nil <- Map.get(state.player, :fishing),
         {:ok, owner} <- Items.owner(state) do
      case Region.reel(owner, hook, angler(state.player)) do
        {:ok, reeled} -> state |> hold(nil) |> reeled(hand, stack, reeled)
        :missing -> state |> hold(nil) |> cast(hand, stack)
        # Its section waits for a write: the player clicks again.
        _ -> state
      end
    else
      nil -> cast(state, hand, stack)
      _ -> state
    end
  end

  defp hold(state, hook), do: %{state | player: Map.put(state.player, :fishing, hook)}

  defp angler(player),
    do: %{
      position: {player.x, player.y, player.z},
      luck: Attributes.luck(player.living.effects, Valimc.Living.attributes(player.living))
    }

  defp cast(state, hand, stack) do
    player = state.player
    sound(state, "minecraft:entity.fishing_bobber.throw", 0.5)
    levels = Enchant.levels(stack)
    context = %{this: Enchantments.view(state), tool: stack.item_id, stack: stack}
    # `getFishingTimeReduction`, in seconds, and `getFishingLuckBonus`.
    lure = max(0.0, Enchant.value(:fishing_time_reduction, levels, context, 0.0))
    luck = max(0, trunc(Enchant.value(:fishing_luck_bonus, levels, context, 0.0)))
    {:ok, dimensions} = Valimc.Living.PlayerBody.dimensions(player)

    {body, at} =
      FishingHook.cast(
        Projectiles.owner(player),
        {player.x * 1.0, player.y * 1.0, player.z * 1.0},
        player.y + Float32.round(dimensions["eye_height"]),
        {player.yaw, player.pitch},
        luck,
        trunc(Float32.round(lure * 20.0))
      )

    uuid = :crypto.strong_rand_bytes(16)

    state =
      case Items.spawn(state, [Store.body_record(body, uuid, at)]) do
        :ok -> hold(state, uuid)
        _ -> state
      end

    Noise.use_item(player, stack, :item_interact_start)
    Valimc.Player.Swing.item(state, hand, stack)
  end

  defp reeled(state, hand, stack, %{wear: wear, items: items} = reeled) do
    player = state.player

    if reeled.hooked or reeled.caught,
      do:
        Advancements.trigger(player.uuid, :fishing_rod_hooked, %{
          rod: stack,
          entity: reeled.entity,
          item: items
        })

    if reeled.caught do
      for %{item_id: id} <- items, id in fishes(), do: Statistics.award(player.uuid, :fish_caught)
    end

    state = if wear > 0, do: Placement.wear_held(state, hand, wear), else: state
    sound(state, "minecraft:entity.fishing_bobber.retrieve", 1.0)
    Noise.use_item(player, stack, :item_interact_finish)
    state
  end

  # `Level.playSound(null, ...)`: the player hears it from the server too.
  defp sound(%{player: %{x: x, y: y, z: z} = player}, name, volume) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    pitch = Float32.round(0.4 / Float32.round(:rand.uniform() * 0.4 + 0.8))
    packet = CombatPackets.sound(name, "neutral", {x, y, z}, volume, pitch, seed)
    key = Grid.section(player.dimension, Grid.chunk_key(floor(x), floor(z)))
    World.publish(key, {:sound, {x, y, z}, 16.0, packet})
  end
end
