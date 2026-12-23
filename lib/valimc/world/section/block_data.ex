defmodule Valimc.World.Section.BlockData do
  @moduledoc """
  The data of a section's blocks as whole compounds (VMC-005d), owned
  containers and preserved ones alike: what a placed item gives a block, what
  a pick takes from it and what its loot copies.
  """
  alias Valimc.Blocks.{BlockData, Sign}
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.{Grid, NBT}
  alias Valimc.Protocol.Packets
  alias Valimc.World.{BlockEntities, Blocks, StoredContainers}
  alias Valimc.World.Section.Rules

  import Valimc.World.Section, only: [route_key: 1]

  # Blocks that hold no data ValiMC reads (a bell, a comparator) take none.
  @holding ~w(minecraft:banner minecraft:skull minecraft:enchanting_table)

  @doc "The compound of the block at `position`, or nil: an owned container's or a preserved one."
  def tag(state, position) do
    block = Blocks.get(state.blocks, position)

    cond do
      Types.type_id(block) == nil ->
        nil

      entry = state.containers.entries[position] ->
        StoredContainers.tag(position, block, entry)

      true ->
        BlockEntities.tag(state.block_entities, position, block) ||
          if(Sign.sign?(block), do: Sign.write(Sign.blank(), position, block))
    end
  end

  @doc "The stack a pick of the block at `position` gives, with its data when `data`, or nil."
  def picked(state, position, data) do
    block = Blocks.get(state.blocks, position)
    BlockData.picked(block, tag(state, position), data)
  end

  @doc """
  The block just placed at `position` with the compound its item gives it
  (`BlockData.compound/4`): an owned container's contents and name, else a
  preserved compound, shown to those who see it. Components a container keeps
  but nothing reads are not kept.
  """
  def put(state, nil), do: state

  def put(state, {{x, _, z} = position, {:compound, fields}}) do
    block = Blocks.get(state.blocks, position)
    type = Types.type_id(block)
    owned = Valimc.Blocks.block_entity(block) != nil
    fields = if owned, do: Map.delete(fields, "components"), else: fields

    with true <- owned or Types.type_name(type) in @holding,
         {:ok, nbt} <- BlockEntities.encode_nbt({:compound, fields}),
         {:ok, entities, _} <-
           BlockEntities.put(
             state.block_entities,
             %{position => {type, nbt}},
             &Blocks.get(state.blocks, &1)
           ) do
      {containers, entities} =
        StoredContainers.adopt(
          Map.update!(state.containers, :entries, &Map.delete(&1, position)),
          entities,
          state.key,
          [position],
          &Blocks.get(state.blocks, &1)
        )

      chunk = Grid.chunk_key(x, z)

      state =
        Rules.light_changed(%{state | containers: containers, block_entities: entities}, [chunk])

      with packet when packet != nil <- Rules.preserved_update(state, position) do
        frame = Packets.frame(packet, Valimc.config(:compression_threshold))
        Valimc.World.publish(route_key(state), {:block_batch, [{chunk, frame}]})
      end

      state
    else
      _ -> state
    end
  end

  @doc """
  The preserved compounds at `positions`, whose blocks are about to go, as
  `ContainerSpills.loot/2` reads them.
  """
  def kept(state, positions) do
    for position <- positions,
        is_map_key(state.block_entities.entries, position),
        block = Blocks.get(state.blocks, position),
        entry = BlockEntities.live(state.block_entities, position, block),
        entry != nil,
        {:ok, tag} = NBT.read(entry.nbt),
        do: %{position: position, block: block, entry: %{compound: tag}}
  end

  @doc """
  The container at `position` about to break, whose compound holds what ValiMC
  keeps but does not own (a lock), as an owned one, so its contents spill and
  its item takes its name. A shulker box's item would keep the lock, so it
  stays as it is.
  """
  def release(state, position) do
    block = Blocks.get(state.blocks, position)

    case StoredContainers.release(
           state.containers,
           state.block_entities,
           state.key,
           position,
           block
         ) do
      {:ok, containers, entities} ->
        %{state | containers: containers, block_entities: entities}

      :error ->
        state
    end
  end
end
