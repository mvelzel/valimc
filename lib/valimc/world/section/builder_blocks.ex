defmodule Valimc.World.Section.BuilderBlocks do
  @moduledoc """
  This section's structure blocks and jigsaw blocks (VMC-054c), by the rules of
  `Valimc.Blocks.StructureBlock` and `Valimc.Blocks.Jigsaw` over their
  preserved compounds (`Valimc.World.BlockEntities`).

  The group keeps what a block says and hears its power. Saving and placing a
  structure reads and writes many sections, so it is never done here: a player's
  screen starts it as a command, and power hands it to the group's runner
  (`Valimc.World.CommandRuns`).
  """
  import Valimc.World.Section
  require Logger
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.{Jigsaw, StructureBlock}
  alias Valimc.Data.NBT
  alias Valimc.World.{BlockEntities, Blocks, CommandRuns}
  alias Valimc.World.Section.{Rules, Uses}

  @structure Types.type_named("minecraft:structure_block")
  @kept %{structure: StructureBlock, jigsaw: Jigsaw}

  @doc "Whether a block of `state` is one of them."
  def builder?(state), do: kind(state) != nil

  defp kind(state) do
    cond do
      StructureBlock.structure_block?(state) -> :structure
      Jigsaw.jigsaw?(state) -> :jigsaw
      true -> nil
    end
  end

  @doc "`{block, record}` of the structure block or jigsaw block at `position`, or nil."
  def at(state, position) do
    block = Blocks.get(state.blocks, position)

    if kind = kind(block) do
      {block,
       state.block_entities |> BlockEntities.tag(position, block) |> @kept[kind].read(block)}
    end
  end

  @doc "The compound of the block at `position`."
  def tag(state, position) do
    {block, record} = at(state, position)
    @kept[kind(block)].write(record, position)
  end

  defp write(state, position, block, record) do
    tag = @kept[kind(block)].write(record, position)

    case BlockEntities.write(state.block_entities, position, Types.type_id(block), tag) do
      {:ok, entities} ->
        %{state | block_entities: entities}

      {:error, reason} ->
        Logger.warning("Block entity at #{inspect(position)} not kept: #{inspect(reason)}")
        state
    end
  end

  @doc """
  A use by a player who may use operator blocks: `{:used, state}`, the client
  opens the screen itself, else `:pass`.
  """
  def use(state, epoch, position, grant) do
    with %{operator: true, hand: _} <- grant,
         true <- builder?(Blocks.get(state.blocks, position)),
         true <- Uses.use_granted?(state, epoch, position, %{grant | hand: :main}),
         do: {:used, state},
         else: (_ -> :pass)
  end

  @doc """
  The block at `position` with `fields` of its record changed, shown to those who
  see it: `{:ok, record, state}`, `{:ok, nil, state}` where none of that kind is,
  or an error. A structure block's state follows its mode.
  """
  def edit(state, position, kind, fields) do
    with {block, record} <- at(state, position), true <- kind(block) == kind do
      record = struct!(record, fields)
      state = write(state, position, block, record)

      with {:ok, state} <- turn(state, position, block, record) do
        Rules.publish_block_entity(state, position)
        {:ok, record, state}
      end
    else
      _ -> {:ok, nil, state}
    end
  end

  @doc "The block at `position` was loaded from a compound: its state takes its mode (`updateBlockState`)."
  def loaded(state, position) do
    with {block, %StructureBlock{} = record} <- at(state, position),
         {:ok, state} <- turn(state, position, block, record),
         do: state,
         else: (_ -> state)
  end

  defp turn(state, position, block, %StructureBlock{mode: mode}) do
    if StructureBlock.mode(block) == mode do
      {:ok, state}
    else
      input = %{actions: [{:edit, position, block, StructureBlock.state(mode), nil}]}

      case Rules.rule_run(state, input) do
        {state, nil} -> {:ok, %{state | rule_backlog: [input | state.rule_backlog]}}
        {state, _} -> {:ok, state}
      end
    end
  end

  defp turn(state, _position, _block, _record), do: {:ok, state}

  @doc "The signals the block rules found at structure blocks (`StructureBlock.neighborChanged`)."
  def powered(state, []), do: state

  def powered(state, signals) do
    Enum.reduce(signals, state, fn {position, on}, state ->
      case in_region?(state, position) and at(state, position) do
        {block, %StructureBlock{powered: was} = record} when was != on ->
          if on, do: trigger(state, position, record)
          write(state, position, block, %{record | powered: on})

        _ ->
          state
      end
    end)
  end

  # One that has no name, and one that holds data, does nothing.
  defp trigger(state, position, %{mode: mode, name: name}) when name != nil and mode != :data do
    CommandRuns.run(%{
      key: {state.dimension, position},
      repeat: false,
      next: {:structure, state.dimension, position}
    })
  end

  defp trigger(_state, _position, _record), do: :ok

  @doc "The corner structure blocks named `name` from `min` to `max` in this section."
  def corners(state, {x0, y0, z0}, {x1, y1, z1}, name) do
    for {{x, y, z} = position, %{type: @structure, nbt: nbt}} <- state.block_entities.entries,
        x in x0..x1 and y in y0..y1 and z in z0..z1,
        {:ok, tag} = NBT.read(nbt),
        %{mode: :corner, name: ^name} <-
          [StructureBlock.read(tag, Blocks.get(state.blocks, position))],
        do: position
  end
end
