defmodule Valimc.Player.Carts do
  @moduledoc """
  Placing minecarts by hand (`MinecartItem.useOn`, VMC-046b2): the one the
  item's entity data names, on a rail, in its middle, half a block up on a slope; and what a player writes in a
  command block minecart (VMC-046b3).
  """
  alias Valimc.Admin.Permissions
  alias Valimc.Blocks.Rails
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Cart, Creation, Store}
  alias Valimc.Player.{Attack, Buckets, Noise}
  alias Valimc.Protocol.{Packets, Wire}
  alias Valimc.World
  alias Valimc.World.{GameRules, Region}

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @doc "Whether `stack` is a minecart ValiMC has."
  def handles?(nil), do: false
  def handles?(stack), do: Cart.of_item(stack.item_id) != nil

  @doc "Use the minecart `stack` on the block at `position`: whether it was placed."
  def place(state, {x, y, z} = position, stack) do
    dimension = state.player.dimension

    with %{^position => rail} <- Buckets.read(dimension, [position]),
         true <- Rails.rail?(rail),
         type when type != nil <- Creation.type(stack),
         true <- Cart.cart?(type),
         operator = Permissions.operator?(state.player),
         {:ok, body} <- Creation.from_item(stack, type, :dispenser, 0.0, operator),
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

  @doc "`handleSetCommandMinecart`: a game master in creative sets a minecart's command."
  def command(state, payload) do
    {id, rest} = Wire.take_varint(payload)
    {command, <<track>>} = Wire.take_string(rest)
    true = track in 0..1

    if master?(state) do
      with {:ok, %{uuid: uuid}, owner} <- Attack.near(state, id),
           :ok <- Region.ride(owner, uuid, {:command, command, track == 1}),
           true <- command != "" do
        works = GameRules.get(:command_blocks_work)
        key = if(works, do: "advMode.setCommand.success", else: "advMode.setCommand.disabled")
        say(state, Valimc.Text.translatable(key, [command]))
      else
        _ -> state
      end
    else
      say(state, Valimc.Text.translatable("advMode.notAllowed"))
    end
  end

  # `canUseGameMasterBlocks`.
  defp master?(state),
    do: state.inventory.infinite_materials and Permissions.level(state.player) >= 2

  defp say(state, message) do
    send_packets(state, [Packets.chat(message)])
    state
  end
end
