defmodule Valimc.Player.SpawnEggs do
  @moduledoc """
  A spawn egg in a player's hand (VMC-043f, `SpawnEggItem`): used on a block
  its mob comes out of the cell clicked, or the one in front of a solid
  block; on a spawner it sets the mob; used at a fluid the mob comes out of
  the source looked at. The body is `Valimc.Entity.Creation`'s, which
  `/summon` and dispensers share. An egg used on a mob is the mob's
  section's (`Region.interact_entity/3`).
  """
  alias Valimc.Admin.Permissions
  alias Valimc.Blocks.{BlockEntityTypes, Dispensing}
  alias Valimc.Blocks.Placement, as: Rules
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Creation, Store}
  alias Valimc.Player.{Buckets, Noise}
  alias Valimc.Protocol.{ItemStack, Packets}
  alias Valimc.{Text, World}
  alias Valimc.World.{GameRules, Region}

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @spawners [
    BlockEntityTypes.type_named("minecraft:mob_spawner"),
    BlockEntityTypes.type_named("minecraft:trial_spawner")
  ]

  defdelegate egg?(stack), to: Dispensing, as: :spawn_egg?

  @doc "`SpawnEggItem.useOn` of the block at `request.position`: whether the egg is used up."
  def use_on(state, %{position: position} = request, stack) do
    dimension = state.player.dimension

    with {:ok, type} <- spawnable(stack),
         %{^position => block} <- Buckets.read(dimension, [position]) do
      if BlockEntityTypes.type_id(block) in @spawners do
        spawner(state, position, stack, type)
      else
        # A block with a shape gives the cell in front of it.
        {shape, _offset} = Creation.shape(block, position)
        above = shape.boxes != [] and request.face == 1
        cell = if shape.boxes == [], do: position, else: Rules.adjacent(request)
        spawn(state, stack, type, cell, &Creation.point(type, cell, &1, above))
      end
    else
      _ -> false
    end
  end

  @doc "`SpawnEggItem.use`: the source looked at gives the mob, at the cell's bottom."
  def use(state, stack) do
    with %{miss: false, position: {x, y, z} = cell} <- Buckets.aim(state.player, :empty),
         true <- Valimc.Admin.Protection.may_interact?(state.player.uuid, cell),
         {:ok, type} <- spawnable(stack),
         %{^cell => block} <- Buckets.read(state.player.dimension, [cell]),
         true <- Valimc.Data.Blocks.class(block) == "LiquidBlock" do
      spawn(state, stack, type, cell, fn _ -> {:ok, {x + 0.5, y * 1.0, z + 0.5}} end)
    else
      _ -> false
    end
  end

  # `getType` and `canSpawn`: a peaceful world takes no monsters, not even
  # in a spawner.
  defp spawnable(stack) do
    {difficulty, _} = World.Clock.difficulty()
    type = Creation.type(stack)
    if type != nil and Creation.allowed?(type, difficulty.level), do: {:ok, type}, else: :error
  end

  defp spawn(state, stack, type, {x, y, z}, point) do
    dimension = state.player.dimension

    cells =
      for dx <- -1..1, dy <- -3..1, dz <- -1..1, do: {x + dx, y + dy, z + dz}

    yaw = Creation.yaw(:rand.uniform())

    with {:ok, body} <-
           Creation.from_item(
             stack,
             type,
             :spawn_item_use,
             yaw,
             Permissions.operator?(state.player)
           ),
         {:ok, at} <- point.(&Map.get(Buckets.read(dimension, cells), &1)),
         {:ok, owner} <- World.existing_owner(Grid.section(dimension, Grid.chunk_key(x, z))),
         record = Store.body_record(body, :crypto.strong_rand_bytes(16), at),
         :ok <- Region.drop_items(owner, [record]) do
      Noise.make_at(state.player, :entity_place, {x, y, z})
      true
    else
      _ -> false
    end
  end

  defp spawner(state, {x, _, z} = position, stack, type) do
    if GameRules.get(:spawner_blocks_work) do
      with {:ok, owner} <-
             World.existing_owner(Grid.section(state.player.dimension, Grid.chunk_key(x, z))),
           :ok <- Region.set_spawner(owner, position, type, spawner_data(state, stack)) do
        Noise.make_at(state.player, :block_change, position)
        true
      else
        _ -> false
      end
    else
      send_packets(state, [Packets.chat(Text.translatable("advMode.notEnabled.spawner"))])
      false
    end
  end

  # An operator's egg gives the spawner its entity data too.
  defp spawner_data(state, stack) do
    with true <- Permissions.operator?(state.player),
         %{"data" => {:compound, tags}} <- ItemStack.component(stack, "minecraft:entity_data") do
      tags
    else
      _ -> %{}
    end
  end
end
