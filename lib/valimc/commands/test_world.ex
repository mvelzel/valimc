defmodule Valimc.Commands.TestWorld do
  @moduledoc """
  What a test run does to the world (`TestInstanceBlockEntity`, `StructureUtils`,
  VMC-053r7): placing a test's structure between its barriers, clearing it away, saving
  it, and what its test blocks say. It reads and writes as `/fill` and `/place` do, in
  the process of whoever asks.
  """
  alias Valimc.Blocks.TestInstance
  alias Valimc.Commands.{EntityData, Place, Source, Structures, Targets, World}
  alias Valimc.Data.{Blocks, GameTests, Grid}
  alias Valimc.Text.Error
  alias Valimc.World.{BoxEdit, ForcedChunks, Pois, Region}

  @air Blocks.default_state("air")
  @barrier Blocks.default_state("barrier")
  @bedrock Blocks.default_state("bedrock")
  @instance Blocks.default_state("test_instance_block")
  @poi "minecraft:test_instance"
  # A box is worked through in parts of at most this many blocks a side.
  @part 32
  # The longest side of a structure a test is run in. Vanilla's screens stop at 48; a file
  # may hold more, and a data pack asks for up to 128 blocks of room around it.
  @longest 256
  # How long chunks may take to load or to be made.
  @loading 60_000

  @doc "The source this work is done with."
  def source(dimension), do: %{Source.console() | dimension: dimension, silent: true}

  @doc "The record of the test instance block at `position`, or nil."
  def at(dimension, position) do
    with {:ok, {_, %TestInstance{} = record}} <-
           EntityData.owned(section(dimension, position), &Region.builder_block(&1, position)),
         do: record,
         else: (_ -> nil)
  end

  @doc "The positions of the test instance blocks within `radius` of `center`."
  def near(dimension, center, radius), do: Pois.within(dimension, [@poi], center, radius)

  @doc "The test instance block at `position` with `fields` of its record changed."
  def change(dimension, position, fields) do
    edit = &Region.edit_builder_block(&1, position, :test_instance, fields)

    with {:ok, %TestInstance{} = record} <- EntityData.owned(section(dimension, position), edit),
         do: record,
         else: (_ -> nil)
  end

  defp section(dimension, {x, _, z}), do: Grid.section(dimension, Grid.chunk_key(x, z))

  @doc """
  A test instance block of `test`, turned by `turn` more quarters, at `position`:
  its record (`createTestInstanceBlock`).
  """
  def put(dimension, position, test, size, turn) do
    keep(dimension, [chunk(position)])

    World.edit!(source(dimension), [{position, position}], fn now ->
      {if(now[position] == @instance, do: %{}, else: %{position => @instance}), :ok}
    end)

    change(dimension, position, %{
      test: test,
      size: size,
      turn: turn,
      ignore_entities: false,
      status: :cleared,
      error: nil
    })
  end

  @doc "The size of the structure of the test `id`, or nil."
  def size(dimension, id) do
    with %{structure: structure} <- id && GameTests.get(id),
         do: Structures.size(dimension, structure)
  end

  @doc """
  Clears the room of the test at `position` and places its structure there
  (`placeStructure`): whether there is one that fits. Its chunks stay loaded until
  whoever asked lets them go.
  """
  def place(dimension, position, record) do
    test = record.test && GameTests.get(record.test)

    if test != nil and fits?(record) and Structures.size(dimension, test.structure) != nil do
      keep(dimension, chunks(TestInstance.structure_box(position, record, test)))
      clear(dimension, TestInstance.test_box(position, record, test))

      how = %{
        id: test.structure,
        rotation: TestInstance.turn_name(TestInstance.turned(record, test)),
        mirror: "none",
        integrity: 1.0,
        seed: 0,
        strict: true,
        entities: not record.ignore_entities
      }

      # An empty structure is placed all the same.
      corner = TestInstance.corner(position, record, test)
      Error.catching(fn -> Place.put_template!(source(dimension), how, corner) end)
      true
    else
      false
    end
  end

  @doc "Whether `record` is of a size that is worked on."
  def fits?(%{size: {x, y, z}}), do: Enum.all?([x, y, z], &(&1 in 0..@longest))

  @doc "Barriers around the structure of the test at `position` (`encaseStructure`)."
  def encase(dimension, position, record) do
    shell(
      dimension,
      position,
      record,
      fn now -> now != @instance and now != @barrier end,
      @barrier
    )
  end

  @doc "Takes the barriers away again."
  def open(dimension, position, record),
    do: shell(dimension, position, record, &(&1 == @barrier), @air)

  defp shell(dimension, position, record, change?, state) do
    if fits?(record) do
      test = record.test && GameTests.get(record.test)

      position
      |> TestInstance.shell(record, test)
      |> Enum.filter(fn {_, y, _} -> y in Grid.min_y()..Grid.max_y() end)
      |> Enum.group_by(fn {x, y, z} -> {part(x), part(y), part(z)} end)
      |> Enum.each(fn {_, cells} ->
        set(
          dimension,
          around(cells),
          &Enum.filter(cells, fn cell -> change?.(&1[cell]) end),
          state
        )
      end)
    end

    :ok
  end

  defp part(at), do: Integer.floor_div(at, @part)

  defp around(cells) do
    [{x0, x1}, {y0, y1}, {z0, z1}] =
      for axis <- 0..2, do: cells |> Enum.map(&elem(&1, axis)) |> Enum.min_max()

    {{x0, y0, z0}, {x1, y1, z1}}
  end

  @doc "Leaves nothing in `box` but players (`clearSpaceForStructure`)."
  def clear(dimension, {{x0, y0, z0}, {x1, y1, z1}} = box) do
    keep(dimension, chunks(box))
    {y0, y1} = {max(y0, Grid.min_y()), min(y1, Grid.max_y())}

    for {ax, bx} <- parts(x0, x1), {az, bz} <- parts(z0, z1), {ay, by} <- parts(y0, y1) do
      set(dimension, {{ax, ay, az}, {bx, by, bz}}, &Map.keys/1, @air, [:silent, :told])
    end

    discard(dimension, box, 0)
  end

  defp parts(from, to) when from > to, do: []

  defp parts(from, to) do
    for part <- part(from)..part(to),
        do: {max(from, part * @part), min(to, part * @part + @part - 1)}
  end

  @doc "Takes away what is no player within `room` blocks of `box`."
  def discard(dimension, {{x0, y0, z0}, {x1, y1, z1}}, room) do
    max = {x1 + 1 + room, y1 + 1 + room, z1 + 1 + room}
    dimension |> Targets.touching({x0 - room, y0 - room, z0 - room}, max) |> EntityData.discard()
  end

  @doc "Clears the test at `position` away, its block too: whether there was one."
  def remove(dimension, position) do
    with %TestInstance{} = record <- at(dimension, position) do
      if fits?(record) do
        test = record.test && GameTests.get(record.test)
        clear(dimension, TestInstance.test_box(position, record, test))
        open(dimension, position, record)
      end

      World.destroy!(source(dimension), [position], false)
      true
    else
      _ -> false
    end
  end

  @doc "A floor of bedrock below what is built in the new test at `position` (`/test create`)."
  def floor(dimension, position, record) do
    {{x0, y, z0}, {x1, _, z1}} = TestInstance.structure_box(position, record, nil)

    set(dimension, {{x0, y, z0}, {x1, y, z1}}, &Map.keys/1, @bedrock)
  end

  # `state` in the cells of `box` that `choose` names of what they hold now, one after
  # another as `setBlockAndUpdate` does, or `how` else (`Valimc.World.BlockRules`' `:step`).
  defp set(dimension, box, choose, state, how \\ [:updates]) do
    World.edit!(source(dimension), [box], fn now ->
      cells = now |> choose.() |> Enum.sort_by(fn {x, y, z} -> {z, y, x} end)
      edits = for cell <- cells, now[cell] != state, into: %{}, do: {cell, state}
      steps = for cell <- cells, do: {:step, cell, state, now[cell], 0, how}
      {edits, %{data: %{}, read: %{}, steps: steps}, fn _ -> :ok end}
    end)
  end

  # ---- Chunks ----

  @doc "The chunks a box is in (`intersectingChunks`)."
  def chunks({{x0, _, z0}, {x1, _, z1}}) do
    {ax, az} = Grid.chunk_key(x0, z0)
    {bx, bz} = Grid.chunk_key(x1, z1)
    for x <- ax..bx//1, z <- az..bz//1, do: {x, z}
  end

  defp chunk({x, _, z}), do: Grid.chunk_key(x, z)

  @doc "Forces `chunks` and waits until they are there; `forced/0` tells which it had to."
  def keep(dimension, chunks) do
    case ForcedChunks.change(:add, chunks, dimension) do
      [] -> :ok
      new -> Process.put(__MODULE__, [{dimension, new} | Process.get(__MODULE__, [])])
    end

    wait(dimension, chunks, System.monotonic_time(:millisecond) + @loading)
  end

  defp wait(_dimension, [], _until), do: :ok

  defp wait(dimension, [{x, z} | rest] = chunks, until) do
    cell = {x * 16, Grid.min_y(), z * 16}

    case BoxEdit.read(dimension, cell, cell) do
      {:ok, _} ->
        wait(dimension, rest, until)

      _ ->
        if System.monotonic_time(:millisecond) > until, do: Error.fail!("argument.pos.unloaded")
        Process.sleep(20)
        wait(dimension, chunks, until)
    end
  end

  @doc "The chunks this process forced since it was last asked, by dimension."
  def forced, do: Process.delete(__MODULE__) || []

  @doc "Lets go of chunks `forced/0` gave."
  def release(forced),
    do: for({dimension, chunks} <- forced, do: ForcedChunks.change(:remove, chunks, dimension))

  # ---- Test blocks ----

  @doc """
  What the test blocks in `boxes` (`[{key, box}]`) say: `[{key, position, mode, triggered,
  message}]`, once the game's tick `tick` is over where they are. One that logs has said
  so and may be triggered again.
  """
  def blocks(dimension, boxes, tick) do
    boxes
    |> Enum.flat_map(fn {key, box} ->
      for section <- sections(dimension, box), do: {section, {key, box}}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {section, boxes} ->
      # A group that is far behind is asked what there is now.
      with {:error, _} <- EntityData.owned(section, &Region.test_blocks(&1, boxes, tick)),
           {:error, _} <- EntityData.owned(section, &Region.test_blocks(&1, boxes, 0)),
           do: [],
           else: ({:ok, found} -> found)
    end)
  end

  defp sections(dimension, box),
    do: box |> chunks() |> Enum.map(&Grid.section(dimension, &1)) |> Enum.uniq()

  @doc "Begins at the start block at `position`: it gives power (`TestBlockEntity.trigger`)."
  def begin(dimension, position),
    do: EntityData.owned(section(dimension, position), &Region.start_test(&1, position))
end
