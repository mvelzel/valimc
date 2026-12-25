defmodule Valimc.Player.Spyglass do
  @moduledoc """
  A spyglass held to the eye (VMC-005e, `SpyglassItem`): the use, its sounds
  for the others (the player's client plays its own), and the entity the
  player looks at, which the `using_item` criteria ask for.
  """
  alias Valimc.Data.EntityTypes
  alias Valimc.Physics.Clip
  alias Valimc.Player.{Advancements, Hand, ItemUse, Look, Statistics, Use}
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.World.View

  @item ItemTypes.id("spyglass")
  # `EntityPredicate`'s `looking_at` sees this far.
  @reach 100.0
  # Vanilla looks every tick; the ray costs, and a look lasts longer.
  @every 5

  def spyglass?(%ItemStack{item_id: @item}), do: true
  def spyglass?(_), do: false

  def use(state, hand, stack) do
    Hand.sound(state, "minecraft:item.spyglass.use", :player, false)
    Statistics.used(state, stack)
    state = %{state | active_use: Use.spyglass(stack, hand)}
    ItemUse.publish_item_use(state, Use.start_flags(state.player.use_flags, hand))
  end

  @doc "One tick of the use."
  def tick(%{active_use: %Use{remaining: remaining, hand: hand}} = state) do
    if rem(remaining, @every) == 0 do
      player = state.player

      Advancements.trigger(player.uuid, :using_item, %{
        item: Valimc.Menus.Inventory.held(state.inventory, hand),
        looking_at: fn -> seen(player) end
      })
    end

    state
  end

  @doc "The use ends by its last tick or the player's release."
  def stop(state) do
    Hand.sound(state, "minecraft:item.spyglass.stop_using", :player, false)
    ItemUse.stop_item_use(state)
  end

  @doc "The uuid of the entity the player looks at (`PlayerPredicate`), or nil."
  def looking_at(player),
    do: with({_at, view} <- looked_at(player, fn _ -> true end), do: view.uuid)

  # The nearest entity on the player's look that `wanted` takes, with no block before it.
  defp looked_at(player, wanted) do
    {eye, to} = Look.ray(player, @reach)

    with {at, view} <- Look.entity(player, eye, to, wanted),
         world = View.new(player.dimension),
         %{miss: true} <- Clip.clip(eye, at, :none, &View.block(world, &1), :collider) do
      {at, view}
    else
      _ -> nil
    end
  end

  # The nearest living one, as the advancements' predicates take it.
  defp seen(player) do
    with {_at, view} <- looked_at(player, &EntityTypes.living?(&1[:type] || "")) do
      %{
        type: view.type,
        position: view.at,
        dimension: player.dimension,
        baby: false,
        equipment: %{},
        components: %{}
      }
    end
  end
end
