defmodule Valimc.Commands.Tests do
  @moduledoc """
  `/test` and the buttons of a test instance block (`TestCommand`, `TestFinder`,
  `TestInstanceBlockEntity`, VMC-053r7): which tests are meant, and what else is done with
  them than running, which `Valimc.Commands.TestRun` does.
  """
  alias Valimc.Blocks.TestInstance
  alias Valimc.Commands.{Feedback, Source, Structures, TestRun, TestRuns, TestWorld}
  alias Valimc.Data.{Blocks, Box, GameTests, Grid, Registries, Tags}
  alias Valimc.Physics.Clip
  alias Valimc.Player.{Look, PlayerList}
  alias Valimc.Protocol.TestBlocks
  alias Valimc.Text
  alias Valimc.Text.{Error, Render}
  alias Valimc.World.{BoxEdit, Dimension, View}

  @nearby 250
  @close 15
  # The longest side of a test that is made here.
  @longest 48
  @per_row 8
  # How many tests one command runs at most.
  @most 10_000
  @once {1, true}

  @doc "`/test …`."
  def test(%{"tests" => {:matching, _, _} = tests, literals: [kind | _]} = arguments, source),
    do: act(kind, %{arguments | "tests" => matching!(tests)}, source)

  def test(%{literals: [kind | _]} = arguments, source), do: act(kind, arguments, source)

  @doc "The tests there are, as `suggestTestInstanceIds` names them."
  def suggest(_path, _arguments, _source),
    do: {:resources, GameTests.names()}

  # `ResourceSelectorArgument.Result`: all whose name `pattern` fits, at least one.
  defp matching!({:matching, registry, pattern}) do
    fits =
      pattern
      |> Regex.escape()
      |> String.replace("\\*", ".*")
      |> String.replace("\\?", ".")
      |> then(&Regex.compile!("\\A" <> &1 <> "\\z"))

    case Enum.filter(Registries.names(Tags.current(), registry), &(&1 =~ fits)) do
      [] -> Error.fail!("argument.resource_selector.not_found", [pattern, registry])
      names -> names
    end
  end

  # ---- Running ----

  defp act("run", arguments, source), do: run(source, wanted(arguments), arguments)

  defp act("runmultiple", %{"tests" => tests} = arguments, source),
    do: run(source, {tests |> copies(Map.get(arguments, "amount", 1)), []}, %{})

  defp act("runthese", arguments, source),
    do: run(source, {[], near(source, @nearby)}, arguments)

  defp act("runclosest", arguments, source), do: run(source, {[], closest(source)}, arguments)
  defp act("runthat", arguments, source), do: run(source, {[], looked_at(source)}, arguments)

  defp act("runfailed", arguments, source) do
    failed = TestRuns.failed()

    failed =
      if arguments["onlyRequiredTests"],
        do: Enum.filter(failed, &match?(%{required: true}, GameTests.get(&1))),
        else: failed

    run(source, {failed, []}, arguments)
  end

  defp act("verify", arguments, source) do
    TestRuns.stop()
    infos = infos(source, wanted(arguments), @once, 0)
    TestRuns.start(fn -> TestRun.verify(source, infos) end)
    1
  end

  defp act("stop", _arguments, _source) do
    TestRuns.stop()
    1
  end

  # ---- Tests that stand somewhere ----

  defp act("resetclosest", _arguments, source), do: reset(source, closest(source))
  defp act("resetthese", _arguments, source), do: reset(source, near(source, @nearby))
  defp act("resetthat", _arguments, source), do: reset(source, looked_at(source))
  defp act("clearthat", _arguments, source), do: clear(source, looked_at(source))
  defp act("clearthese", _arguments, source), do: clear(source, near(source, @nearby))

  defp act("clearall", arguments, source) do
    radius = arguments |> Map.get("radius", @nearby) |> max(0) |> min(1024)
    clear(source, near(source, radius))
  end

  defp act("locate", %{"tests" => tests}, source) do
    Feedback.system(source, Text.translatable("commands.test.locate.started"))

    found =
      for dimension <- if(tests == [], do: [], else: Dimension.ids()),
          at <- TestWorld.near(dimension, cell(source.position), @nearby),
          %{test: test} = record <- [TestWorld.at(dimension, at)],
          test in tests,
          do: {dimension, at, record}

    Enum.each(found, &located(source, &1))
    if found == [], do: Error.fail!("commands.test.error.no_test_instances")
    show_player(source, found |> Enum.map(&elem(&1, 0)) |> Enum.uniq())
    Feedback.success(source, Text.translatable("commands.test.locate.done", [length(found)]))
    length(found)
  end

  # ---- One that is made ----

  defp act("create", %{"id" => id} = arguments, source) do
    width = Map.get(arguments, "width", 5)
    size = {width, Map.get(arguments, "height", width), Map.get(arguments, "depth", width)}

    if Enum.any?(Tuple.to_list(size), &(&1 > @longest)),
      do: Error.fail!("commands.test.error.too_large", [@longest])

    if Enum.any?(Tuple.to_list(size), &(&1 < 1)),
      do: Error.refuse!("A test's structure is at least one block a side")

    dimension = source.dimension

    letting_go(fn ->
      at = position(source, dimension)
      TestWorld.clear(dimension, TestInstance.structure_box(at, %TestInstance{size: size}, nil))
      record = TestWorld.put(dimension, at, id, size, 0)
      TestWorld.floor(dimension, at, record)
    end)

    text = Text.translatable("commands.test.create.success", [name(id)])
    Feedback.success(source, text)
    1
  end

  defp act("pos", arguments, source) do
    player = Source.player!(source)
    {eye, to} = Look.ray(player, 10.0)
    cells = Clip.cells(eye, to)
    {:ok, states} = BoxEdit.read(source.dimension, least(cells), most(cells))
    at = Clip.clip(eye, to, :none, &states[&1]).position

    case containing(source.dimension, at, @close) || containing(source.dimension, at, @nearby) do
      nil ->
        Error.fail!("commands.test.error.no_test_containing_pos", Tuple.to_list(at))

      {position, record} ->
        # `getStructurePos`, which knows of no room around it.
        {bx, by, bz} = position
        {x, y, z} = relative = {elem(at, 0) - bx, elem(at, 1) - by - 1, elem(at, 2) - bz - 1}
        variable = Map.get(arguments, "var", "pos")

        coordinates =
          "commands.test.coordinates"
          |> Text.translatable([x, y, z])
          |> Text.style([
            {"bold", true},
            {"color", "green"},
            {"hover_event", Text.show_text(Text.translatable("commands.test.coordinates.copy"))},
            {"click_event",
             {:compound,
              %{
                "action" => {:string, "copy_to_clipboard"},
                "value" =>
                  {:string, "final BlockPos #{variable} = new BlockPos(#{x}, #{y}, #{z});"}
              }}}
          ])

        text = [Render.string(name(record.test)), coordinates]
        text = Text.translatable("commands.test.relative_position", text)
        Feedback.success(source, text, false)
        PlayerList.deliver(player.pid, {:packet, TestBlocks.highlight(at, relative)})
        1
    end
  end

  # ---- Runs ----

  defp wanted(%{"tests" => tests}), do: {tests, []}

  # Vanilla has no limit, and runs out of memory.
  defp copies(tests, amount) do
    if length(tests) * amount > @most, do: Error.refuse!("At most #{@most} tests run at a time")
    List.flatten(List.duplicate(tests, max(amount, 0)))
  end

  defp run(source, wanted, how) do
    TestRuns.stop()

    retry =
      {Map.get(how, "numberOfTimes", 1), Map.get(how, "untilFailed", how["numberOfTimes"] == nil)}

    # Those only run by hand run if there is no other.
    infos =
      case Enum.split_with(
             infos(source, wanted, retry, Map.get(how, "rotationSteps", 0)),
             & &1.test.manual_only
           ) do
        {manual, []} -> manual
        {_, others} -> others
      end

    if infos == [] do
      Feedback.success(source, Text.translatable("commands.test.no_tests"), false)
      0
    else
      text = Text.translatable("commands.test.run.running", [length(infos)])
      Feedback.success(source, text, false)
      per_row = Map.get(how, "testsPerRow", @per_row)
      TestRuns.start(fn -> TestRun.run(source, infos, per_row) end)
      1
    end
  end

  # Those that stand somewhere, then those that are to be placed.
  defp infos(source, {tests, places}, retry, turn) do
    Enum.flat_map(places, &standing(source, &1, retry)) ++
      for id <- tests,
          test = GameTests.get(id),
          test != nil,
          structure?(source, test),
          dimension = dimension(source, test),
          do: TestRun.info(test, dimension, turn, nil, retry)
  end

  defp standing(source, at, retry) do
    with %TestInstance{} = record <- TestWorld.at(source.dimension, at) do
      test = record.test && GameTests.get(record.test)

      cond do
        test == nil ->
          text = Text.translatable("commands.test.error.non_existant_test", [name(record.test)])
          Feedback.failure(source, text)
          []

        structure?(source, test) ->
          [TestRun.info(test, source.dimension, record.turn, at, retry)]

        true ->
          []
      end
    else
      _ ->
        key = "commands.test.error.test_instance_not_found.position"
        Feedback.failure(source, Text.translatable(key, Tuple.to_list(at)))
        []
    end
  end

  defp structure?(source, test) do
    found = Structures.size(source.dimension, test.structure) != nil

    unless found do
      text = Text.translatable("commands.test.error.structure_not_found", [test.structure])
      Feedback.failure(source, text)
    end

    found
  end

  defp dimension(source, test) do
    case Dimension.parse(test.dimension) do
      {:ok, dimension} ->
        dimension

      _ ->
        text = "Could not resolve level for dimension: #{test.dimension}"
        Feedback.failure(source, Text.literal(text))
        nil
    end
  end

  # ---- Which stand where ----

  defp near(source, radius),
    do: TestWorld.near(source.dimension, cell(source.position), radius)

  defp closest(source) do
    {x, y, z} = cell(source.position)

    source
    |> near(@close)
    |> Enum.sort_by(fn {a, b, c} -> abs(a - x) + abs(b - y) + abs(c - z) end)
    |> Enum.take(1)
  end

  defp looked_at(source) do
    # Vanilla breaks down without a player (`getPlayer().getCamera()`).
    {eye, to} = source |> Source.player!() |> Look.ray(@nearby * 1.0)
    {x, y, z} = cell(source.position)

    seen =
      for at <- near(source, @nearby),
          %{} = record <- [TestWorld.at(source.dimension, at)],
          {{x0, y0, z0}, {x1, y1, z1}} = TestInstance.structure_box(at, record, facts(record)),
          Box.clip({x0, y0, z0, x1 + 1, y1 + 1, z1 + 1}, eye, to) != nil,
          do: at

    seen
    |> Enum.sort_by(fn {a, b, c} -> (a - x) ** 2 + (b - y) ** 2 + (c - z) ** 2 end)
    |> Enum.take(1)
  end

  defp containing(dimension, at, radius) do
    Enum.find_value(TestWorld.near(dimension, at, radius), fn position ->
      with %{} = record <- TestWorld.at(dimension, position),
           {min, max} = TestInstance.structure_box(position, record, facts(record)),
           true <- Enum.all?(0..2, &(elem(at, &1) in elem(min, &1)..elem(max, &1)//1)),
           do: {position, record},
           else: (_ -> nil)
    end)
  end

  defp facts(record), do: record.test && GameTests.get(record.test)

  # `getTestName`.
  defp name(nil), do: Text.translatable("test_instance_block.invalid_test")
  defp name(id), do: Text.literal(id)

  # ---- Resetting and clearing ----

  defp reset(source, places) do
    TestRuns.stop()
    infos = Enum.flat_map(places, &standing(source, &1, @once))
    letting_go(fn -> for info <- infos, do: reset(source, source.dimension, info.at) end)
    if infos == [], do: Error.fail!("commands.test.clear.error.no_tests")
    text = Text.translatable("commands.test.reset.success", [length(infos)])
    Feedback.success(source, text)
    length(infos)
  end

  # `resetTest`.
  defp reset(source, dimension, at) do
    with %TestInstance{} = record <- TestWorld.at(dimension, at) do
      TestWorld.open(dimension, at, record)

      if TestWorld.place(dimension, at, record) do
        text = Text.translatable("test_instance_block.reset_success", [name(record.test)])
        Feedback.system(source, Text.color(text, "green"))
      end

      TestWorld.change(dimension, at, %{status: :cleared, error: nil, errors: []})
    end
  end

  defp clear(source, places) do
    TestRuns.stop()
    count = letting_go(fn -> Enum.count(places, &TestWorld.remove(source.dimension, &1)) end)
    if count == 0, do: Error.fail!("commands.test.clear.error.no_tests")
    Feedback.success(source, Text.translatable("commands.test.clear.success", [count]))
    count
  end

  # Chunks this work had to load are let go of after it.
  defp letting_go(work) do
    work.()
  after
    TestWorld.release(TestWorld.forced())
  end

  # ---- The buttons of a test instance block ----

  @doc "What a player's button at the test instance block at `position` asks (`handleTestInstanceBlockAction`)."
  def press(source, action, position) do
    with %TestInstance{} = record <- TestWorld.at(source.dimension, position),
         do: press(action, source, position, record)

    :ok
  end

  # `test_instance_block_status`: what its screen shows of the test it names.
  defp press({asked, id}, source, _at, _record) do
    test = id && GameTests.get(id)

    size =
      if asked == :query and test != nil,
        do: Structures.size(source.dimension, test.structure)

    PlayerList.deliver(source.player.pid, {:packet, TestBlocks.status(describe(test), size)})
  end

  defp press(:reset, source, at, _record),
    do: letting_go(fn -> reset(source, source.dimension, at) end)

  defp press(:save, source, at, record), do: save(source, at, record)

  # Vanilla exports to the folder its developers name, if any.
  defp press(:export, source, at, record) do
    if save(source, at, record),
      do: Feedback.system(source, red(Text.literal("Test structure exporting is disabled")))
  end

  defp press(:run, source, at, record) do
    test = facts(record)
    place = Tuple.to_list(at)

    cond do
      test == nil ->
        text = Text.translatable("test_instance_block.error.no_test", place)
        Feedback.system(source, red(text))

      Structures.size(source.dimension, test.structure) == nil ->
        text = Text.translatable("test_instance_block.error.no_test_structure", place)
        Feedback.system(source, red(text))

      true ->
        TestWorld.change(source.dimension, at, %{errors: []})
        TestRuns.stop()
        text = Text.translatable("test_instance_block.starting", [test.id])
        Feedback.system(source, text)
        info = TestRun.info(test, source.dimension, record.turn, at, @once)
        TestRuns.start(fn -> TestRun.run(Source.console(), [info], @per_row) end)
    end
  end

  # `saveTest`: the box as it stands, whichever way its test is turned.
  defp save(source, {x, y, z} = at, record) do
    test = facts(record)

    case (test && test.structure) || record.test do
      nil ->
        text = Text.translatable("test_instance_block.error.unable_to_save", Tuple.to_list(at))
        Feedback.system(source, red(text))
        false

      structure ->
        how = %{ignore_entities: record.ignore_entities, without: [Blocks.id("air")]}
        Structures.save(source.dimension, structure, {x, y + 1, z + 1}, record.size, how)
        true
    end
  end

  defp red(text), do: Text.color(text, "red")

  # `GameTestInstance.describe`.
  defp describe(nil), do: red(Text.translatable("test_instance.description.no_test"))

  defp describe(test) do
    {type, function} =
      case test.run do
        {:function, function} -> {"function", [{"function", Text.literal(function)}]}
        :blocks -> {"block_based", []}
      end

    rows =
      [{"type", Text.translatable("test_instance.type.#{type}")} | function] ++
        [
          {"structure", Text.literal(test.structure)},
          {"batch", Text.literal(GameTests.environment_name(test.environment))},
          {"dimension", Text.literal(test.dimension)}
        ]

    rows
    |> Enum.map(fn {name, value} -> row(name, value) end)
    |> Enum.reduce(&Text.append(&2, &1))
  end

  defp row(name, value) do
    "test_instance.description.#{name}"
    |> Text.translatable([Text.color(value, "blue")])
    |> Text.append(Text.literal("\n"))
  end

  # ---- Where to go ----

  @doc "Where a test is placed for `source`: before it, on the ground (`createTestPositionAround`)."
  def position(source, dimension) do
    {x, y, z} = surface(source, dimension)
    {x, y, z + 3}
  end

  defp surface(source, dimension) do
    {x, _, z} = source |> stands() |> cell()
    # Loads the chunk as well, for as long as the run is on.
    TestWorld.keep(dimension, [Grid.chunk_key(x, z)])
    {:ok, y} = View.height(View.new(dimension), x, z, :world_surface)
    {x, y, z}
  end

  defp stands(%{player: nil, position: position}), do: position
  defp stands(%{player: player}), do: {player.x, player.y, player.z}

  @doc "Says how to come back and how to go to the tests in `dimensions` (`outputTestCoordinates`)."
  def show_places(source, dimensions) do
    unless there?(source, dimensions) do
      show_player(source, dimensions)

      for dimension <- dimensions do
        {x, y, z} = letting_go(fn -> surface(source, dimension) end)
        id = Dimension.name(dimension)
        [_, path] = String.split(id, ":", parts: 2)

        "test.run.coordinates"
        |> Text.translatable([x, y, z, path])
        |> link("yellow", "/execute in #{id} run tp @s #{x} #{y} #{z} 0 0")
        |> then(&Feedback.success(source, &1, false))
      end
    end

    :ok
  end

  defp show_player(source, dimensions) do
    player = source.player

    if player != nil and not there?(source, dimensions) do
      {x, y, z} = source |> stands() |> cell()
      id = Dimension.name(player.dimension)
      [_, path] = String.split(id, ":", parts: 2)
      turned = "#{floor(player.yaw)} #{floor(player.pitch)}"

      "test.player.coordinates"
      |> Text.translatable([x, y, z, path])
      |> link("gold", "/execute in #{id} run tp @s #{x} #{y} #{z} #{turned}")
      |> then(&Feedback.success(source, &1, false))
    end
  end

  # `isPlayerInCurrentTestDimension`.
  defp there?(%{player: nil}, _dimensions), do: false

  defp there?(%{player: player}, dimensions),
    do: dimensions == [:overworld] and player.dimension == :overworld

  defp located(source, {dimension, {x, y, z}, record}) do
    # Three blocks before it, facing it (`Rotation.rotate(NORTH)`).
    {dx, dz, yaw} = elem({{0, -3, 0}, {3, 0, 90}, {0, 3, 180}, {-3, 0, 270}}, record.turn)
    id = Dimension.name(dimension)
    [_, path] = String.split(id, ":", parts: 2)
    {sx, _, sz} = cell(source.position)

    distance =
      if dimension == source.dimension,
        do: Integer.to_string(floor(:math.sqrt((sx - x) ** 2 + (sz - z) ** 2))),
        else: "N/A"

    coordinates =
      "chat.coordinates"
      |> Text.translatable([x, y, z])
      |> Text.append(Text.literal(" ->[#{path}]"))
      |> link("green", "/execute in #{id} run tp @s #{x + dx} #{y} #{z + dz} #{yaw} 0")

    text = Text.translatable("commands.test.locate.found", [coordinates, distance])
    Feedback.success(source, text, false)
  end

  defp link(text, color, command) do
    "chat.square_brackets"
    |> Text.translatable([text])
    |> Text.style([
      {"color", color},
      {"click_event", Text.suggest_command(command)},
      {"hover_event", Text.show_text(Text.translatable("chat.coordinates.tooltip"))}
    ])
  end

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}
  defp least(cells), do: corner(cells, &Enum.min/1)
  defp most(cells), do: corner(cells, &Enum.max/1)

  defp corner(cells, pick),
    do:
      0..2
      |> Enum.map(fn axis -> cells |> Enum.map(&elem(&1, axis)) |> pick.() end)
      |> List.to_tuple()
end
