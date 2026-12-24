defmodule Valimc.Player.Compasses do
  @moduledoc """
  Compasses set on a lodestone (VMC-097b, `CompassItem`): used on one, a
  compass points to it from then on, and once the lodestone is gone it
  points nowhere (`LodestoneTracker.tick`). A session looks at the
  lodestones its player's compasses follow in the dimension it is in; one in
  a chunk nobody holds is loaded once to look. A player without such a
  compass costs a comparison a tick.
  """
  alias Valimc.Data.{Blocks, Grid}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{CreativeInventory, Hand, ItemUse, Placement}
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.World.{Dimension, Sounds, View}

  @compass ItemTypes.id("compass")
  @lodestone Blocks.default_state("lodestone")
  @tracker "minecraft:lodestone_tracker"
  # What the vanilla player ticks: armour, storage and hotbar, the off hand.
  @slots 5..45
  @load_ms 10_000

  @doc "What a session without such compasses holds as `compasses`."
  def none, do: %{source: nil, marks: [], asked: MapSet.new()}

  def compass?(%ItemStack{item_id: @compass}), do: true
  def compass?(_), do: false

  def lodestone?(block), do: block == @lodestone

  @doc "The compass in `hand` used on the lodestone at `position`."
  def set(state, hand, position) do
    Sounds.play(position, "minecraft:item.lodestone_compass.lock", :player)
    held = Inventory.held(state.inventory, hand)
    target = %{"dimension" => Dimension.name(state.player.dimension), "pos" => position}
    compass = put(held, %{"target" => target, "tracked" => true})

    if held.count == 1 and not state.inventory.infinite_materials,
      do: Hand.used(state, hand, %{eat: false, hand: {:become, compass}}),
      else: state |> Placement.use_one(hand) |> Hand.give(%{compass | count: 1})
  end

  defp put(stack, tracker), do: put_in(stack.components[@tracker], tracker)

  @doc "One tick of the player."
  def tick(%{inventory: %{slots: slots}, compasses: %{source: source}} = state)
      when source !== slots do
    marks =
      for slot <- @slots,
          %{components: %{@tracker => %{"tracked" => true, "target" => %{} = target}}} <-
            [slots[slot]],
          do: {slot, target["dimension"], target["pos"]}

    look(%{state | compasses: %{state.compasses | source: slots, marks: marks}})
  end

  def tick(state), do: look(state)

  defp look(%{compasses: %{marks: []}} = state), do: state

  defp look(%{compasses: %{marks: marks}, player: %{dimension: dimension}} = state) do
    name = Dimension.name(dimension)
    view = View.new(dimension)

    Enum.reduce(marks, state, fn
      {slot, ^name, {x, y, z} = position}, state ->
        cond do
          not Dimension.in_height?(y, dimension) -> forget(state, slot)
          block = View.block(view, position) -> check(state, slot, block)
          true -> ask(state, dimension, Grid.chunk_key(x, z))
        end

      _, state ->
        state
    end)
  end

  defp check(state, _slot, @lodestone), do: state
  defp check(state, slot, _block), do: forget(state, slot)

  defp forget(state, slot) do
    compass = put(Inventory.get(state.inventory, slot), %{"target" => nil, "tracked" => true})
    {:ok, inventory} = Inventory.replace(state.inventory, slot, compass)

    %{state | inventory: inventory}
    |> CreativeInventory.resync_inventory()
    |> ItemUse.publish_equipment()
  end

  # The chunk becomes readable to the next ticks; only the first asks.
  defp ask(%{compasses: %{asked: asked} = compasses} = state, dimension, chunk) do
    if MapSet.member?(asked, {dimension, chunk}) do
      state
    else
      Task.Supervisor.start_child(Valimc.TransferWorkers, fn ->
        deadline = System.monotonic_time(:millisecond) + @load_ms
        View.await(View.new(dimension), [chunk], :spawn_search, deadline)
      end)

      %{state | compasses: %{compasses | asked: MapSet.put(asked, {dimension, chunk})}}
    end
  end
end
