defmodule Valimc.Player.Maps do
  @moduledoc """
  The maps a player carries (VMC-051d1, `MapItem.inventoryTick`): each tick
  the session writes where it is and how it carries each map for the map's
  owner to read (`Valimc.World.Maps`), which marks the player, draws what a
  hand holds and sends the packets. A player without maps costs a comparison.
  """
  use Valimc.Data.Tags
  alias Valimc.Menus.{Inventory, MapItems}
  alias Valimc.Player.Hand
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.World.{Dimension, Maps}
  alias Valimc.World.Maps.MapData

  @empty ItemTypes.id("map")
  tagged(hiding(tags), do: MapSet.new(ids(tags, "item", "map_invisibility_equipment")))

  # What the vanilla player ticks: armour, storage and hotbar, the off hand.
  @slots 5..45

  @doc "What a session without maps holds as `carried_maps`."
  def none, do: %{source: nil, maps: %{}, hidden: false}

  @doc "One tick of the player."
  def tick(%{inventory: %{slots: slots, selected: selected}, carried_maps: carried} = state) do
    if carried.source == {selected, slots} do
      write(state, carried.maps, carried.maps)
      state
    else
      maps = carried(slots, selected)
      for {id, _} <- carried.maps, not is_map_key(maps, id), do: Maps.leave(id, uuid(state))
      hidden = Enum.any?(5..8, &hiding?(slots[&1]))
      state = %{state | carried_maps: %{source: {selected, slots}, maps: maps, hidden: hidden}}
      write(state, maps, carried.maps)
      state
    end
  end

  defp write(_state, maps, _before) when map_size(maps) == 0, do: :ok

  defp write(%{player: player} = state, maps, before) do
    row = %{
      name: player.name,
      dimension: Dimension.name(player.dimension),
      at: {player.x, player.z},
      yaw: player.yaw,
      frames: [],
      hidden: state.carried_maps.hidden,
      connection: state.connection,
      threshold: state.threshold
    }

    for {id, stacks} <- maps,
        do: Maps.carry(id, player.uuid, Map.merge(row, stacks), not is_map_key(before, id))

    :ok
  end

  # The maps by id: how many stacks, how many of them in a hand, and where
  # they point to.
  defp carried(slots, selected) do
    for slot <- @slots, id = map_id(slots[slot]), reduce: %{} do
      maps ->
        held = if slot in [36 + selected, 45], do: 1, else: 0
        marks = marks(slots[slot])

        Map.update(maps, id, %{count: 1, held: held, marks: marks}, fn stacks ->
          %{
            count: stacks.count + 1,
            held: stacks.held + held,
            marks: Enum.uniq(stacks.marks ++ marks)
          }
        end)
    end
  end

  defp map_id(nil), do: nil
  defp map_id(stack), do: MapItems.id(stack)

  defp marks(stack), do: ItemStack.component(stack, "minecraft:map_decorations") || []

  defp hiding?(nil), do: false
  defp hiding?(%{item_id: id}), do: MapSet.member?(hiding(), id)

  @doc "The player leaves the game with its maps."
  def leave(%{carried_maps: %{maps: maps}} = state),
    do: for({id, _} <- maps, do: Maps.leave(id, uuid(state)))

  defp uuid(state), do: state.player.uuid

  ## A new map

  def empty?(%ItemStack{item_id: @empty}), do: true
  def empty?(_), do: false

  @doc "An empty map becomes one of where the player is (`EmptyMapItem.use`)."
  def create(state, hand) do
    %{x: x, z: z, dimension: dimension} = state.player
    state = Valimc.Player.Swing.item(state, hand, Inventory.held(state.inventory, hand))
    Hand.sound_from(state, "minecraft:ui.cartography_table.take_result", :player, true)
    id = Maps.create(MapData.fresh(Dimension.name(dimension), floor(x), floor(z), 0))
    map = %ItemStack{ItemStack.new("filled_map") | components: %{"minecraft:map_id" => id}}
    Hand.fill(state, hand, map)
  end
end
