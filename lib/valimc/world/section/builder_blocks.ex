defmodule Valimc.World.Section.BuilderBlocks do
  @moduledoc """
  This section's structure blocks and jigsaw blocks (VMC-054c) and its test blocks and
  test instance blocks (VMC-053r7), by the rules of `Valimc.Blocks.StructureBlock`,
  `Jigsaw`, `TestBlock` and `TestInstance` over their preserved compounds
  (`Valimc.World.BlockEntities`).

  The group keeps what a block says and hears its power. Saving and placing a
  structure reads and writes many sections, so it is never done here: a player's
  screen starts it as a command, and power hands it to the group's runner
  (`Valimc.World.CommandRuns`). A run of tests asks what the test blocks say each tick
  (`tested/2`).
  """
  import Valimc.World.Section
  require Logger
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.{Jigsaw, StructureBlock, TestBlock, TestInstance}
  alias Valimc.Data.NBT
  alias Valimc.World.{BlockEntities, Blocks, CommandRuns}
  alias Valimc.World.Section.{Rules, Uses}

  @structure Types.type_named("minecraft:structure_block")
  @test Types.type_named("minecraft:test_block")
  @kept %{
    structure: StructureBlock,
    jigsaw: Jigsaw,
    test: TestBlock,
    test_instance: TestInstance
  }

  @doc "Whether a block of `state` is one of them."
  def builder?(state), do: kind(state) != nil

  defp kind(state) do
    cond do
      StructureBlock.structure_block?(state) -> :structure
      Jigsaw.jigsaw?(state) -> :jigsaw
      TestBlock.test_block?(state) -> :test
      TestInstance.instance?(state) -> :test_instance
      true -> nil
    end
  end

  @doc "`{block, record}` of the one at `position`, or nil."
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
        powers(%{state | block_entities: entities}, position, record)

      {:error, reason} ->
        Logger.warning("Block entity at #{inspect(position)} not kept: #{inspect(reason)}")
        state
    end
  end

  # What a start block gives is kept where the block rules look for it.
  defp powers(state, position, %TestBlock{mode: :start, powered: true}),
    do: %{state | comparators: Map.put(state.comparators, position, 15)}

  defp powers(state, position, %TestBlock{}),
    do: %{state | comparators: Map.delete(state.comparators, position)}

  defp powers(state, _position, _record), do: state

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
  or an error. The state of one with a mode follows it.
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
    case at(state, position) do
      {block, %StructureBlock{} = record} ->
        {:ok, state} = turn(state, position, block, record)
        state

      # A test block's does not (`TestBlockEntity.loadAdditional`).
      {_, %TestBlock{} = record} ->
        state |> untriggered(position) |> powers(position, record)

      _ ->
        state
    end
  end

  defp turn(state, position, block, %module{mode: mode})
       when module in [StructureBlock, TestBlock] do
    if module.mode(block) == mode,
      do: {:ok, state},
      else: {:ok, act(state, {:edit, position, block, module.state(mode), nil})}
  end

  defp turn(state, _position, _block, _record), do: {:ok, state}

  # Now, or as soon as the block rules may run.
  defp act(state, action) do
    input = %{actions: [action]}

    case Rules.rule_run(state, input) do
      {state, nil} -> %{state | rule_backlog: [input | state.rule_backlog]}
      {state, _} -> state
    end
  end

  @doc "The signals the block rules found at these blocks (their `neighborChanged`)."
  def powered(state, []), do: state

  def powered(state, signals) do
    Enum.reduce(signals, state, fn {position, on}, state ->
      case in_region?(state, position) and at(state, position) do
        {block, %StructureBlock{powered: was} = record} when was != on ->
          if on, do: trigger(state, position, record)
          write(state, position, block, %{record | powered: on})

        {block, %TestBlock{powered: was, mode: mode} = record}
        when was != on and mode != :start ->
          state = write(state, position, block, %{record | powered: on})
          if on, do: triggered(state, position, record), else: state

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

  # ---- Tests ----

  # `TestBlockEntity.trigger` of one that power reached.
  defp triggered(state, position, record) do
    if record.mode == :log, do: log(position, record)
    %{state | triggered: MapSet.put(state.triggered, position)}
  end

  defp untriggered(state, position),
    do: %{state | triggered: MapSet.delete(state.triggered, position)}

  @doc "Blocks changed: a test block that went was never triggered where a new one comes."
  def changed(state, changes) do
    gone =
      for position <- state.triggered,
          is_map_key(changes, position) and not TestBlock.test_block?(changes[position]),
          do: position

    Enum.reduce(gone, state, &untriggered(&2, &1))
  end

  defp log(position, %{mode: mode, message: message}) do
    if String.trim(message) != "",
      do: Logger.info("Test #{mode} (at #{inspect(position)}): #{message}")
  end

  @doc "The start block at `position` gives power from now on: `{whether there is one, state}`."
  def start(state, position) do
    case at(state, position) do
      {block, %TestBlock{mode: :start} = record} ->
        log(position, record)
        state = write(state, position, block, %{record | powered: true})
        {true, act(state, {:opened, position})}

      _ ->
        {false, state}
    end
  end

  @doc """
  What the test blocks in `boxes` (`[{key, {min, max}}]`) say, as `[{key, position, mode,
  triggered?, message}]`. One that logs has said so, unless its test is done.
  """
  def tested(state, boxes) do
    blocks =
      for {position, %{type: @test}} <- state.block_entities.entries,
          {block, %TestBlock{message: message}} <- [at(state, position)],
          do: {position, TestBlock.mode(block), position in state.triggered, message}

    found =
      for {key, box} <- boxes,
          {position, mode, triggered, message} <- blocks,
          inside?(position, box),
          do: {key, position, mode, triggered, message}

    done = for {key, _, :accept, true, _} <- found, into: MapSet.new(), do: key

    state =
      for {key, position, :log, true, _} <- found, key not in done, reduce: state do
        state -> untriggered(state, position)
      end

    {found, state}
  end

  defp inside?({x, y, z}, {{x0, y0, z0}, {x1, y1, z1}}),
    do: x in x0..x1//1 and y in y0..y1//1 and z in z0..z1//1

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
