defmodule Valimc.World.Section.CommandBlocks do
  @moduledoc """
  This section's command blocks (VMC-053r2), by `Valimc.Blocks.CommandBlock`'s
  rules over their preserved compounds (`Valimc.World.BlockEntities`).

  A due tick decides here, in the group, what runs; the command runs in the
  group's runner (`Valimc.World.CommandRuns`), which comes back with its result
  (`step/3`, `{:ran, ...}`). That writes the result, tells the comparators, and
  walks on along the chain to the next command, whose condition reads the
  blocks as they then are. The whole chain keeps the tick it began in, so a
  block a chain comes to twice ends it, as in vanilla.
  """
  import Valimc.World.Section
  require Logger
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.{ChestBlockEntity, CommandBlock}
  alias Valimc.Data.{Error, Grid, NBT}
  alias Valimc.World.{BlockEntities, Blocks, Chunk, CommandRuns, GameRules, RegionGeneration}
  alias Valimc.World.Section.{Rules, Uses}

  # Chain blocks without a command to run that one step passes: a ring of
  # them goes round until the limit, which must not hold up the group.
  @passed 64
  @type_id Types.type_named("minecraft:command_block")

  # ---- Its record ----

  @doc "`{block, record}` of the command block at `position`, or nil."
  def at(state, position), do: at(state.blocks, state.block_entities, position)

  defp at(blocks, entities, position) do
    block = Blocks.get(blocks, position)

    if CommandBlock.command_block?(block) do
      record = entities |> BlockEntities.tag(position, block) |> CommandBlock.read(block)

      {block,
       case entities.runs do
         %{^position => time} when record.update -> %{record | last: time}
         _ -> record
       end}
    end
  end

  # When it last ran changes at every run, and only matters within a tick, so
  # that alone is kept in memory and stored with the next other change.
  defp put(state, position, block, old, new) do
    entities = state.block_entities

    entities = %{
      entities
      | runs:
          if(new.last,
            do: Map.put(entities.runs, position, new.last),
            else: Map.delete(entities.runs, position)
          )
    }

    if %{new | last: nil} == %{old | last: nil},
      do: %{state | block_entities: entities},
      else: write(%{state | block_entities: entities}, position, block, new)
  end

  defp write(state, position, block, record) do
    tag = CommandBlock.write(record, position)

    case BlockEntities.write(state.block_entities, position, Types.type_id(block), tag) do
      {:ok, entities} ->
        %{state | block_entities: entities}

      {:error, reason} ->
        Logger.warning("Command block at #{inspect(position)} not kept: #{inspect(reason)}")
        state
    end
  end

  # `setSuccessCount` and `updateNeighbourForOutputSignal`.
  defp result(state, position, block, old, new) do
    state = put(state, position, block, old, new)

    if old.successes == new.successes do
      state
    else
      input = %{actions: [{:output_changed, position}]}

      case Rules.rule_run(state, input) do
        {state, nil} -> %{state | rule_backlog: [input | state.rule_backlog]}
        {state, _} -> state
      end
    end
  end

  @doc "The compound of the command block at `position`."
  def tag(state, position) do
    {_, record} = at(state, position)
    CommandBlock.write(record, position)
  end

  @doc "What a comparator reads of the command block at `position` in `entities`."
  def signal(entities, position) do
    with %{type: @type_id, nbt: nbt} <- entities.entries[position],
         {:ok, {:compound, %{"SuccessCount" => count}}} <- NBT.read(nbt),
         do: NBT.to_integer(count, 32) || 0,
         else: (_ -> 0)
  end

  # `markConditionMet`: a conditional block asks the one behind it, which may
  # stand in a section beside this one.
  defp met?(state, position, block) do
    case CommandBlock.facts(block) do
      %{conditional: false} ->
        true

      %{facing: {dx, dy, dz}} ->
        case near(state, moved(position, {-dx, -dy, -dz})) do
          {_, %{successes: successes}} -> successes > 0
          nil -> false
        end
    end
  end

  defp near(state, {x, y, z} = position) do
    key = Grid.region_key(Grid.chunk_key(x, z))

    cond do
      not Chunk.valid_y?(y) ->
        nil

      key == state.key ->
        if in_region?(state, position), do: at(state, position)

      true ->
        with %{blocks: blocks, block_entities: entities, absent_set: absent} <-
               state.siblings[key],
             false <- MapSet.member?(absent, Grid.chunk_key(x, z)),
             do: at(blocks, entities, position),
             else: (_ -> nil)
    end
  end

  defp moved({x, y, z}, {dx, dy, dz}), do: {x + dx, y + dy, z + dz}

  defp schedule(state, position, block),
    do:
      Rules.schedule_ticks(state, [
        {:schedule, position,
         Valimc.Data.Blocks.default_state(
           Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(block))
         ), 1, 0}
      ])

  # ---- Power and ticks ----

  @doc "The signals the block rules found at command blocks (`setPoweredAndUpdate`)."
  def powered(state, []), do: state

  def powered(state, signals) do
    Enum.reduce(signals, state, fn {position, on}, state ->
      case in_region?(state, position) and at(state, position) do
        {block, %{powered: was} = old} when was != on ->
          new = %{old | powered: on}

          if on and not old.auto and CommandBlock.facts(block).mode != :sequence do
            state
            |> put(position, block, old, %{new | met: met?(state, position, block)})
            |> schedule(position, block)
          else
            put(state, position, block, old, new)
          end

        _ ->
          state
      end
    end)
  end

  @doc "The due tick of the command block at `position` (`CommandBlock.tick`)."
  def tick(state, position) do
    with {block, old} <- at(state, position) do
      %{mode: mode, conditional: conditional} = CommandBlock.facts(block)

      new = if mode == :auto, do: %{old | met: met?(state, position, block)}, else: old

      state =
        cond do
          mode == :sequence -> state
          old.met -> execute(state, position, block, old, new)
          conditional -> result(state, position, block, old, %{new | successes: 0})
          true -> put(state, position, block, old, new)
        end

      if mode == :auto and (new.powered or new.auto),
        do: schedule(state, position, block),
        else: state
    else
      nil -> state
    end
  end

  # `CommandBlock.execute`: its command, then its chain.
  defp execute(state, position, block, old, new) do
    time = state.game_tick
    left = GameRules.get(:max_command_sequence_length)

    {state, next} =
      case CommandBlock.start(new, time, works?()) do
        {:run, new} ->
          {put(state, position, block, old, new),
           {:run, job(state, position, block, new, time, left)}}

        started ->
          new = with {:done, new} <- started, do: new, else: (:again -> new)
          state = result(state, position, block, old, new)
          chain(state, position, CommandBlock.facts(block).facing, time, left)
      end

    if next != :done do
      CommandRuns.run(%{
        key: {state.dimension, position},
        repeat: CommandBlock.facts(block).mode == :auto,
        next: next
      })
    end

    state
  end

  defp works?, do: GameRules.get(:command_blocks_work)

  defp job(state, {x, y, z} = position, block, record, time, left) do
    %{yaw: yaw, facing: facing} = CommandBlock.facts(block)
    dimension = state.dimension

    %{
      command: record.command,
      time: time,
      track: record.track,
      name: CommandBlock.name(record),
      dimension: dimension,
      position: {x + 0.5, y + 0.5, z + 0.5},
      rotation: {yaw, 0.0},
      then: fn result -> {:step, dimension, position, {:ran, result, facing, time, left}} end
    }
  end

  # ---- A runner's steps ----

  @doc "What a runner asks of the section that holds `position`: `{next, state}`."
  def step(state, position, {:ran, {successes, output}, facing, time, left}) do
    state =
      case at(state, position) do
        {block, old} ->
          new = CommandBlock.ran(old, time, successes, output)
          result(state, position, block, old, new)

        nil ->
          state
      end

    {state, next} = chain(state, position, facing, time, left)
    {next, state}
  end

  def step(state, position, {:chain, time, left}) do
    {state, next} = chain_block(state, position, time, left, @passed)
    {next, state}
  end

  # `executeChain`, from the block before.
  defp chain(state, position, facing, time, left),
    do: chain_block(state, moved(position, facing), time, left, @passed)

  defp chain_block(state, _position, _time, left, _passed) when left <= 0 do
    limit = max(GameRules.get(:max_command_sequence_length), 0)
    Logger.warning("Command Block chain tried to execute more than #{limit} steps!")
    {state, :done}
  end

  defp chain_block(state, {x, y, z} = position, time, left, passed) do
    chunk = Grid.chunk_key(x, z)

    cond do
      not Chunk.valid_y?(y) ->
        {state, :done}

      passed == 0 or Grid.region_key(chunk) != state.key ->
        {state, {:step, state.dimension, position, {:chain, time, left}}}

      RegionGeneration.absent?(state.generation, chunk) ->
        {state, :done}

      true ->
        with {block, old} <- at(state, position),
             %{mode: :sequence, facing: facing} <- CommandBlock.facts(block) do
          on = &chain_block(&1, moved(position, facing), time, left - 1, passed - 1)

          if old.powered or old.auto,
            do: chained(state, position, block, old, {time, left - 1}, on),
            else: on.(state)
        else
          _ -> {state, :done}
        end
    end
  end

  defp chained(state, position, block, old, {time, left}, on) do
    new = %{old | met: met?(state, position, block)}

    case if(new.met, do: CommandBlock.start(new, time, works?()), else: :unmet) do
      :unmet ->
        on.(result(state, position, block, old, %{new | successes: 0}))

      :again ->
        {put(state, position, block, old, new), :done}

      {:done, new} ->
        on.(result(state, position, block, old, new))

      {:run, new} ->
        {put(state, position, block, old, new),
         {:run, job(state, position, block, new, time, left)}}
    end
  end

  # ---- Players and commands ----

  @doc """
  A use by a player who may use operator blocks: `{{:command_block, packet},
  state}` with what its screen shows, else `:pass`.
  """
  def use(state, epoch, position, grant) do
    with %{operator: true, hand: _} <- grant,
         true <- CommandBlock.command_block?(Blocks.get(state.blocks, position)),
         true <- Uses.use_granted?(state, epoch, position, %{grant | hand: :main}) do
      {block, record} = at(state, position)
      shown = NBT.encode(CommandBlock.shown(record, position), NBT.disk_limits())
      packet = ChestBlockEntity.data_packet(position, Types.type_id(block), shown)
      {{:command_block, packet}, state}
    else
      _ -> :pass
    end
  end

  @doc "A player placed the blocks `edits`; `data` is what the item gave (`setPlacedBy`)."
  def placed(state, edits, data) do
    Enum.reduce(edits, state, fn {position, block}, state ->
      if CommandBlock.command_block?(block) and not given?(data) and in_region?(state, position) do
        {_, old} = at(state, position)
        track = GameRules.get(:send_command_feedback)

        put(state, position, block, old, %{
          old
          | track: track,
            auto: CommandBlock.blank(block).auto
        })
      else
        state
      end
    end)
  end

  # Whether the item had block entity data, not only a name.
  defp given?({_, {:compound, fields}}),
    do: Map.drop(fields, ~w(id x y z components CustomName)) != %{}

  defp given?(nil), do: false

  @doc """
  The block entity at `position` was loaded from a compound where `old` was
  (`at/2`): one that becomes always active begins to run (`setAutomatic`).
  """
  def loaded(state, position, {_, %{auto: false}}) do
    with {block, %{auto: true, powered: false} = record} <- at(state, position),
         true <- CommandBlock.facts(block).mode != :sequence do
      begin(state, position, block, record)
    else
      _ -> state
    end
  end

  def loaded(state, _position, _old), do: state

  # `CommandBlockEntity.scheduleTick`.
  defp begin(state, position, block, record) do
    state
    |> put(position, block, record, %{record | met: met?(state, position, block)})
    |> schedule(position, block)
  end

  @doc """
  An operator's edit of the command block at `position` (`handleSetCommandBlock`):
  `{:ok, works?, state}`, `{:ok, nil, state}` where there is none, or an error.
  """
  def edit(state, position, update) do
    case at(state, position) do
      nil ->
        {:ok, nil, state}

      {block, old} ->
        to = CommandBlock.turned(block, update.mode, update.conditional)

        with {:ok, state} <- turn(state, position, block, to) do
          new = %{
            old
            | command: update.command,
              successes: 0,
              track: update.track,
              output: if(update.track, do: old.output),
              auto: update.auto
          }

          state = write(state, position, to, new)

          switched = CommandBlock.facts(block).mode != update.mode

          begins =
            (update.auto and not old.auto and not old.powered and update.mode != :sequence) or
              (switched and update.mode == :auto and (old.powered or update.auto))

          state = if begins, do: begin(state, position, to, new), else: state
          {:ok, works?(), state}
        end
    end
  end

  defp turn(state, _position, block, block), do: {:ok, state}

  defp turn(state, position, block, to) do
    case Rules.rule_run(state, %{actions: [{:edit, position, block, to, nil}]}) do
      {_, nil} -> Error.retry(:region_busy)
      {state, _} -> {:ok, state}
    end
  end
end
