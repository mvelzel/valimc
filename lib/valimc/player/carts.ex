defmodule Valimc.Player.Carts do
  @moduledoc """
  Placing minecarts by hand (`MinecartItem.useOn`, VMC-046b2): on a rail,
  in its middle, half a block up on a slope.
  """
  alias Valimc.Blocks.Rails
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Body, Cart, Store}
  alias Valimc.Player.{Buckets, Noise}
  alias Valimc.World
  alias Valimc.World.Region

  @doc "Whether `stack` is a minecart ValiMC has."
  def handles?(nil), do: false
  def handles?(stack), do: Cart.of_item(stack.item_id) != nil

  @doc "Use the minecart `stack` on the block at `position`: whether it was placed."
  def place(state, {x, y, z} = position, stack) do
    dimension = state.player.dimension

    with %{^position => rail} <- Buckets.read(dimension, [position]),
         true <- Rails.rail?(rail),
         {:ok, body} <- Body.new(Cart.of_item(stack.item_id)),
         body = %{body | custom_name: stack.components["minecraft:custom_name"]},
         rise = if(Rails.slope?(rail), do: 0.5625, else: 0.0625),
         at = {x + 0.5, y + rise, z + 0.5},
         record = Store.body_record(body, :crypto.strong_rand_bytes(16), at),
         {:ok, owner} <- World.existing_owner(Grid.section(dimension, Grid.chunk_key(x, z))),
         :ok <- Region.place_vehicle(owner, record) do
      Noise.make_at(state.player, :entity_place, position)
      true
    else
      _ -> false
    end
  end
end
