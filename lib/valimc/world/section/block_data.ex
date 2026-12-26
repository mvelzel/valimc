defmodule Valimc.World.Section.BlockData do
  @moduledoc """
  The data of a section's blocks as whole compounds (VMC-005d), owned
  containers and preserved ones alike: what a placed item gives a block, what
  a pick takes from it and what its loot copies.
  """
  alias Valimc.Blocks.{Beehive, BlockData, CommandBlock, Sign}
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.{Grid, NBT}
  alias Valimc.Protocol.{ItemData, Packets}
  alias Valimc.Text.SavedData
  alias Valimc.World.{BlockEntities, Blocks, StoredContainers}
  alias Valimc.World.Section.{BuilderBlocks, CommandBlocks, Hives, Rules}

  import Valimc.World.Section, only: [route_key: 1]

  # Blocks that hold no data ValiMC reads (a bell, a comparator) take none.
  @holding ~w(minecraft:beehive minecraft:banner minecraft:skull minecraft:enchanting_table
              minecraft:beacon minecraft:command_block minecraft:copper_golem_statue
              minecraft:ender_chest minecraft:structure_block minecraft:jigsaw
              minecraft:test_block minecraft:test_instance_block)

  @doc "The compound of the block at `position`, or nil: an owned container's or a preserved one."
  def tag(state, position) do
    block = Blocks.get(state.blocks, position)

    cond do
      Types.type_id(block) == nil ->
        nil

      entry = state.containers.entries[position] ->
        StoredContainers.tag(position, block, entry)

      CommandBlock.command_block?(block) ->
        CommandBlocks.tag(state, position)

      BuilderBlocks.builder?(block) ->
        BuilderBlocks.tag(state, position)

      Beehive.hive?(block) ->
        Hives.tag(state, position)

      true ->
        BlockEntities.tag(state.block_entities, position, block) ||
          if(Sign.sign?(block), do: Sign.write(Sign.blank(), position, block))
    end
  end

  @beacon_effects Enum.map(
                    ~w(speed haste resistance jump_boost strength regeneration),
                    &("minecraft:" <> &1)
                  )

  @comparator Types.type_named("minecraft:comparator")

  # What a chunk's save adds to a compound (`LevelChunk.getBlockEntityNbtForSaving`).
  @chunk_fields ~w(keepPacked)

  @doc """
  The full compound of the block entity at `position`
  (`BlockEntity.saveWithFullMetadata`), or nil: what ValiMC keeps of it over
  what a fresh one of its type saves.
  """
  def whole(state, {x, y, z} = position) do
    if type = Types.type_id(Blocks.get(state.blocks, position)) do
      name = Types.type_name(type)

      kept =
        case tag(state, position) do
          {:compound, fields} -> fields
          nil -> %{}
        end

      kept =
        case state.comparators do
          %{^position => output} when name == "minecraft:comparator" ->
            Map.put(kept, "OutputSignal", {:int, output})

          _ ->
            kept
        end

      fields =
        SavedData.block_entity(name).saved
        |> Map.merge(Map.drop(kept, @chunk_fields))
        |> Map.merge(%{
          "id" => {:string, name},
          "x" => {:int, x},
          "y" => {:int, y},
          "z" => {:int, z}
        })

      # A container saves its loot table instead of its items, and a shulker
      # box no empty list of them.
      itemless =
        is_map_key(fields, "LootTable") or
          (name == "minecraft:shulker_box" and fields["Items"] == NBT.list([]))

      {:compound, if(itemless, do: Map.delete(fields, "Items"), else: fields)}
    end
  end

  @doc """
  The block entity at `position` loaded from `compound`
  (`BlockEntity.loadWithComponents`): `{:ok, state}` or an error. Names its
  type does not read are dropped, and its type and position stay. An owned
  container keeps its viewers; one ValiMC can no longer own closes them.
  """
  def replace(state, {x, y, z} = position, {:compound, fields}) do
    block = Blocks.get(state.blocks, position)

    if type = Types.type_id(block) do
      name = Types.type_name(type)
      names = SavedData.block_entity(name).names

      fields =
        fields
        |> Map.filter(fn {key, _} -> key in names or key == "components" end)
        |> Enum.flat_map(&loaded/1)
        |> Map.new()
        |> Map.merge(%{
          "id" => {:string, name},
          "x" => {:int, x},
          "y" => {:int, y},
          "z" => {:int, z}
        })

      command = CommandBlocks.at(state, position)

      with {:ok, state} <- load(state, position, block, type, {:compound, fields}) do
        state = if command, do: CommandBlocks.loaded(state, position, command), else: state
        state = BuilderBlocks.loaded(state, position)
        state = Rules.light_changed(state, [Grid.chunk_key(x, z)])
        Rules.publish_block_entity(state, position)
        {:ok, Rules.notify_container_changed(state, position)}
      end
    else
      {:error, :no_block_entity}
    end
  end

  @doc """
  The block entities a command's edit of `edited` begins or changes
  (`BlockInput.place`): those at `data`'s positions loaded from their
  compounds, and the other new ones of a type ValiMC keeps no record of as a
  fresh one saves. Returns the positions whose compound `data` changed.
  """
  def load_all(state, edited, data) do
    state =
      Enum.reduce(edited, state, fn position, state ->
        block = Blocks.get(state.blocks, position)

        with true <- Types.unsupported?(block),
             nil <- BlockEntities.live(state.block_entities, position, block),
             {:ok, next} <- replace(state, position, {:compound, %{}}) do
          next
        else
          _ -> state
        end
      end)

    Enum.reduce(data, {state, []}, fn {position, tag}, {state, changed} ->
      before = whole(state, position)

      with true <- before != nil,
           {:ok, next} <- replace(state, position, tag) do
        if NBT.same?(before, whole(next, position)),
          do: {state, changed},
          else: {next, [position | changed]}
      else
        _ -> {state, changed}
      end
    end)
  end

  # Values vanilla's loading drops: of a list of items those that are none.
  defp loaded({"Items", {:list, _} = list}) do
    items =
      for {:compound, item} <- NBT.items(list),
          tag = loaded_item(Map.delete(item, "Slot")),
          tag != nil,
          {:compound, fields} = tag,
          slot = NBT.to_integer(item["Slot"] || {:byte, 0}, 8),
          do: {:compound, Map.put(fields, "Slot", {:byte, slot || 0})}

    [{"Items", NBT.list(items)}]
  end

  defp loaded({"Items", _}), do: []

  defp loaded({name, tag}) when name in ~w(item Book RecordItem) do
    with {:compound, item} <- tag, tag when tag != nil <- loaded_item(item) do
      [{name, tag}]
    else
      _ -> []
    end
  end

  # The effects a beacon can give (`BeaconBlockEntity.VALID_EFFECTS`).
  defp loaded({name, tag}) when name in ~w(primary_effect secondary_effect) do
    with {:string, effect} <- tag,
         effect = qualified(effect),
         true <- effect in @beacon_effects do
      [{name, {:string, effect}}]
    else
      _ -> []
    end
  end

  # `SpawnData` names its entity in full.
  defp loaded({"SpawnData", {:compound, %{"entity" => {:compound, entity}} = fields}}) do
    entity =
      case entity["id"] do
        {:string, id} -> Map.put(entity, "id", {:string, qualified(id)})
        _ -> Map.delete(entity, "id")
      end

    [{"SpawnData", {:compound, Map.put(fields, "entity", {:compound, entity})}}]
  end

  defp loaded({"SpawnData", _}), do: []

  # A pot's sides by name.
  defp loaded({"sherds", tag}) when elem(tag, 0) != :compound, do: []

  defp loaded(field), do: [field]

  defp qualified(id), do: if(String.contains?(id, ":"), do: id, else: "minecraft:" <> id)

  defp loaded_item(item) do
    case ItemData.stack({:compound, item}) do
      {:ok, nil} -> nil
      {:ok, stack} -> ItemData.tag(stack)
      {:unsupported, _} -> {:compound, item}
      _ -> nil
    end
  end

  # A comparator's compound is its output.
  defp load(
         %{comparators: comparators} = state,
         position,
         _block,
         @comparator,
         {:compound, fields}
       )
       when is_map_key(comparators, position) do
    output = NBT.to_integer(fields["OutputSignal"] || {:int, 0}, 32)
    {:ok, %{state | comparators: Map.put(comparators, position, output)}}
  end

  defp load(state, position, block, type, tag) do
    with true <- is_map_key(state.containers.entries, position),
         {:ok, containers} <- StoredContainers.reload(state.containers, position, block, tag) do
      {:ok, %{state | containers: containers}}
    else
      _ -> keep(state, position, type, tag)
    end
  end

  defp keep(state, position, type, tag) do
    with {:ok, entities} <- BlockEntities.write(state.block_entities, position, type, tag) do
      state =
        if is_map_key(state.containers.entries, position),
          do: Rules.close_views(state, [position]),
          else: state

      {containers, entities} =
        StoredContainers.adopt(
          Map.update!(state.containers, :entries, &Map.delete(&1, position)),
          entities,
          state.key,
          [position],
          &Blocks.get(state.blocks, &1)
        )

      {:ok, %{state | containers: containers, block_entities: entities}}
    end
  end

  @doc "The stack a pick of the block at `position` gives, with its data when `data`, or nil."
  def picked(state, position, data) do
    block = Blocks.get(state.blocks, position)
    BlockData.picked(block, tag(state, position), data)
  end

  @doc """
  The block just placed at `position` with the compound its item gives it
  (`BlockData.compound/4`): an owned container's contents, name and components
  nothing reads, else a preserved compound, shown to those who see it.
  """
  def put(state, nil), do: state

  def put(state, {{x, _, z} = position, {:compound, fields}}) do
    block = Blocks.get(state.blocks, position)
    type = Types.type_id(block)
    owned = Valimc.Blocks.block_entity(block) != nil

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

      state |> Hives.placed(position) |> BuilderBlocks.loaded(position)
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
        tag = if(Beehive.hive?(block), do: Hives.tag(state, position), else: read(entry)),
        do: %{position: position, block: block, entry: %{compound: tag}}
  end

  defp read(entry) do
    {:ok, tag} = NBT.read(entry.nbt)
    tag
  end

  @doc """
  The container at `position` about to break, whose compound holds components
  ValiMC keeps but does not own, as an owned one, so its contents spill and its
  item takes its name.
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
