defmodule Valimc.Player.Boats do
  @moduledoc """
  Placing boats and rafts by hand (`BoatItem.use`, VMC-046a1): the player's
  ray stops at a block or any fluid; where it does, the boat the item's
  entity data names appears facing as the player does, unless something is in its box or the player's
  eye is inside an entity it could pick (a boat it stands in).
  """
  alias Valimc.Admin.Permissions
  alias Valimc.Data.{EntityTypes, Grid}
  alias Valimc.Entity.{Boat, Creation, Store, Vehicle}
  alias Valimc.Living.Interaction
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Attack, Buckets, CreativeInventory, Noise}
  alias Valimc.World
  alias Valimc.World.Region

  @doc "Whether `stack` is a boat, raft or a chest form of one."
  def handles?(nil), do: false
  def handles?(stack), do: Boat.of_item(stack.item_id) != nil

  @doc "Use the boat `stack` held in `hand`; the inventory is resynced."
  def place(state, hand, stack) do
    player = state.player

    with %{miss: false, location: {x, y, z}} <- Buckets.aim(player, :any),
         false <- inside_entity?(player),
         type when type != nil <- Creation.type(stack),
         true <- Boat.boat?(type),
         operator = Permissions.operator?(player),
         {:ok, body} <-
           Creation.from_item(stack, type, :spawn_item_use, player.yaw * 1.0, operator),
         record = Store.body_record(body, :crypto.strong_rand_bytes(16), {x, y, z}),
         {:ok, owner} <-
           World.existing_owner(Grid.section(player.dimension, Grid.chunk_key(x, z))),
         :ok <- Region.place_vehicle(owner, record) do
      Noise.make_near(player, :entity_place, {x, y, z})
      state = Valimc.Player.Swing.item(state, hand, stack)

      inventory =
        if state.inventory.infinite_materials do
          state.inventory
        else
          left = if stack.count > 1, do: %{stack | count: stack.count - 1}
          slot = if hand == :main, do: 36 + state.inventory.selected, else: 45
          Inventory.put(state.inventory, slot, left)
        end

      inventory = inventory |> Inventory.cancel_drag() |> Inventory.advance()
      CreativeInventory.resync_inventory(%{state | inventory: inventory})
    else
      _ -> CreativeInventory.resync_inventory(state)
    end
  end

  # Another entity whose box holds the player's eye.
  defp inside_entity?(player) do
    {ex, ey, ez} = Interaction.eye(player)
    {cx0, cz0} = Grid.chunk_key(ex - 4.0, ez - 4.0)
    {cx1, cz1} = Grid.chunk_key(ex + 4.0, ez + 4.0)
    chunks = for cx <- cx0..cx1, cz <- cz0..cz1, do: {cx, cz}
    sections = MapSet.new(chunks, &Grid.section(player.dimension, &1))
    {views, _} = World.visible_entities(sections, chunks)

    Enum.any?(views, fn {_, view} ->
      picked?(view, player) and inside?(box(view), ex, ey, ez)
    end)
  end

  defp picked?(%{kind: :player} = view, player),
    do: view.uuid != player.uuid and not view.spectator

  defp picked?(%{kind: kind}, _player) when kind in [:item, :orb], do: false
  defp picked?(%{type: type}, _player), do: EntityTypes.living?(type) or Vehicle.vehicle?(type)

  defp box(%{kind: :player} = view), do: Attack.box(Map.put(view, :type, "minecraft:player"))
  defp box(view), do: Attack.box(view)

  defp inside?({x0, y0, z0, x1, y1, z1}, x, y, z),
    do: x >= x0 and x < x1 and y >= y0 and y < y1 and z >= z0 and z < z1
end
