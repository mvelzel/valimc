defmodule Valimc.Player.Brushing do
  @moduledoc """
  A brush in a player's hand (VMC-034t, `BrushItem`): used on a block it looks
  at, it goes on for as long as the look stays on blocks. One tick in ten
  brushes, which the others hear (the player's client plays its own sound and
  makes the dust); suspicious blocks give what they hide to
  `Valimc.World.Section.Brushing`, and the brush wears once one is empty.
  """
  alias Valimc.Blocks.Brushable
  alias Valimc.Data.Grid
  alias Valimc.Living.Attributes
  alias Valimc.Player.{Advancements, ItemUse, Look, Placement, Use}
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.World
  alias Valimc.World.{Region, Sounds}

  @item ItemTypes.id("brush")

  def brush?(%ItemStack{item_id: @item}), do: true
  def brush?(_), do: false

  @doc "A use on a block begins (`BrushItem.useOn`), if the look is on one."
  def begin(%{active_use: nil} = state, hand, stack) do
    if Look.block(state.player) do
      state = %{state | active_use: Use.brush(stack, hand, Brushable.ticks())}
      ItemUse.publish_item_use(state, Use.start_flags(state.player.use_flags, hand))
    else
      state
    end
  end

  def begin(state, _hand, _stack), do: state

  @doc "One tick of the use (`onUseTick`): it ends where the look leaves the blocks."
  def tick(%{active_use: %Use{remaining: left, hand: hand}, player: player} = state) do
    case Look.block(player) do
      nil ->
        ItemUse.stop_item_use(state)

      {position, face, block} ->
        if Brushable.stroke?(left), do: stroke(state, hand, position, face, block), else: state
    end
  end

  defp stroke(%{player: player} = state, hand, {x, y, z} = position, face, block) do
    key = Grid.section(player.dimension, Grid.chunk_key(x, z))
    at = {x + 0.5, y + 0.5, z + 0.5}
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    packet = Sounds.packet(Brushable.sound(block), :block, at, seed)
    World.publish(key, {:sound, at, 16.0, packet, state.connection})

    with true <- Brushable.brushable?(block),
         {:ok, owner} <- World.existing_owner(key),
         luck = Attributes.luck(player.living.effects, Valimc.Living.attributes(player.living)),
         {:ok, %{done: done, table: table}} <- Region.brush(owner, position, face, luck) do
      if table,
        do:
          Advancements.trigger(player.uuid, :player_generates_container_loot, %{
            loot_tables: table
          })

      if done, do: Placement.wear_held(state, hand, 1), else: state
    else
      _ -> state
    end
  end
end
