defmodule Valimc.Commands.TestRun do
  @moduledoc """
  One run of tests from beginning to end (`GameTestRunner`, `GameTestInfo`,
  `ReportGameListener`, `BlockBasedTestInstance`, VMC-053r7), in the process
  `Valimc.Commands.TestRuns` starts for it.

  The tests go in batches of those that ask for the same environment and dimension. A batch
  is placed, its environment set up, and its tests then live by the game's ticks until each
  has passed or failed. One that is to be tried again comes in batches of its own when the
  others are done. Every number here is vanilla's, as is the tick a failure is told in: a
  test fails in one tick and says so in the next, looking at its blocks once more.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  require Logger
  alias Valimc.Blocks.TestInstance
  alias Valimc.Commands.{Feedback, Functions, Source, TestRuns, Tests, TestWorld}
  alias Valimc.Data.GameTests
  alias Valimc.Player.PlayerList
  alias Valimc.Text
  alias Valimc.Text.{Error, Render}
  alias Valimc.World.{Attributes, Clock, GameRules, Spawning}

  @batch 50
  @verified 100
  @between_columns 5
  @between_rows 6
  @levels %{"peaceful" => 0, "easy" => 1, "normal" => 2, "hard" => 3}

  @doc "One test of a run: at `at`, or where there is room when that is nil."
  def info(test, dimension, turn, at, {_tries, _halt} = retry) do
    %{
      key: make_ref(),
      # Its report goes on over what is tried again.
      report: make_ref(),
      test: test,
      dimension: dimension,
      turn: turn,
      at: at,
      retry: retry,
      record: nil,
      ticks: 0,
      started: nil,
      looking: false,
      done: false,
      error: nil
    }
  end

  @doc "Runs `infos` for `source`, new ones in rows of `per_row` (`/test run`)."
  def run(source, infos, per_row) do
    begin(source, batches(infos, @batch), %{per_row: per_row, clear: false, halt: false})
  end

  @doc "Runs each of `infos` a hundred times each way round, until one fails (`/test verify`)."
  def verify(source, infos) do
    batches =
      for info <- infos, turn <- 0..3 do
        copies =
          for _ <- 1..@verified,
              do: %{info | key: make_ref(), report: make_ref(), turn: turn, retry: {1, true}}

        {info.test.environment, info.dimension, turn, copies}
      end

    begin(source, batches, %{per_row: 10, clear: true, halt: true})
  end

  # Those that go together, in the order they came (vanilla's is that of a hash map).
  defp batches(infos, size) do
    keys = infos |> Enum.map(&{&1.test.environment, &1.dimension}) |> Enum.uniq()
    groups = Enum.group_by(infos, &{&1.test.environment, &1.dimension})

    for {environment, dimension} = key <- keys,
        {some, index} <- groups[key] |> Enum.chunk_every(size) |> Enum.with_index(),
        do: {environment, dimension, index, some}
  end

  defp begin(source, batches, how) do
    infos = Enum.flat_map(batches, &elem(&1, 3))

    state =
      Map.merge(how, %{
        source: source,
        # Every test of the run in the order they came, those tried again too.
        order: Enum.map(infos, & &1.key),
        infos: Map.new(infos, &{&1.key, &1}),
        reports: %{},
        dimensions: [],
        again: [],
        grids: %{},
        undo: [],
        forced: [],
        size: if(how.halt, do: @verified, else: @batch),
        tick: nil
      })

    case catch_stop(fn ->
           Error.catching(fn -> batch(state, Enum.map(batches, &keys/1), []) end)
         end) do
      {:error, error} -> Feedback.failure(source, error.message)
      _ -> :ok
    end
  end

  defp keys({environment, dimension, index, infos}),
    do: {environment, dimension, index, Enum.map(infos, & &1.key)}

  # `:stop` ends a run wherever it is; its owner then puts the world back.
  defp catch_stop(fun) do
    fun.()
  catch
    :stopped -> :ok
  end

  defp check_stop do
    receive do
      :stop -> throw(:stopped)
    after
      0 -> :ok
    end
  end

  # ---- Batches ----

  defp batch(state, [], _last) do
    state = settle(state)

    case Enum.reverse(state.again) do
      [] ->
        :ok

      again ->
        infos = Enum.map(again, &state.infos[&1])

        Logger.info("Starting re-run of tests: #{Enum.map_join(infos, ", ", & &1.test.id)}")

        batches = infos |> batches(state.size) |> Enum.map(&keys/1)
        batch(%{state | again: []}, batches, [])
    end
  end

  defp batch(state, [{environment, dimension, index, keys} | rest], last) do
    if state.clear, do: for(key <- last, info = state.infos[key], do: cleared(info))
    state = if state.clear, do: %{state | grids: %{}}, else: state
    state = Enum.reduce(keys, state, &placed/2)
    name = GameTests.environment_name(environment)
    count = length(keys)
    Logger.info("Running test environment '#{name}' batch #{index} (#{count} tests)...")
    state = state |> restore() |> set_up(environment, dimension)
    text = Text.translatable("commands.test.batch.starting", [name, index])
    Feedback.success(state.source, text)

    case live(state, keys) do
      {:done, state} -> state |> release() |> batch(rest, keys)
      # What `/test verify` does with the first that fails.
      {:halted, state} -> settle(state)
    end
  end

  defp cleared(info), do: TestWorld.remove(info.dimension, info.at)

  # ---- Placing ----

  # `StructureGridSpawner`, or where it stands already.
  defp placed(key, state) do
    check_stop()
    info = state.infos[key]

    if info.at != nil and not state.clear do
      prepare(state, info, info.at)
    else
      # The first of a dimension stands before whoever asked.
      grid =
        state.grids[info.dimension] ||
          with {x, _, z} = first <- Tests.position(state.source, info.dimension),
               do: %{first: first, next: first, far: z + 1, near: z, count: 0, x: x}

      {x, y, z} = at = grid.next
      state = prepare(state, info, at)
      info = state.infos[key]
      {{x0, _, _}, {x1, _, z1}} = TestInstance.test_box(at, info.record, info.test)
      grid = %{grid | next: {x + x1 - x0 + 1 + @between_columns, y, z}}
      grid = %{grid | far: max(grid.far, z1 + 1), count: grid.count + 1}

      grid =
        if grid.count >= state.per_row do
          row = z + grid.far - grid.near + @between_rows
          %{grid | next: {grid.x, y, row}, near: row, far: row + 1, count: 0}
        else
          grid
        end

      %{state | grids: Map.put(state.grids, info.dimension, grid)}
    end
  end

  # `prepareTestStructure`, and `startExecution(1)`.
  defp prepare(state, info, at) do
    %{test: test, dimension: dimension} = info
    size = TestWorld.size(dimension, test.id)
    record = TestWorld.put(dimension, at, test.id, size || {1, 1, 1}, info.turn)

    error =
      if not TestWorld.place(dimension, at, record),
        do: at_tick(Text.translatable("test.error.structure.failure", [test.id]), 0)

    TestWorld.encase(dimension, at, record)
    ticks = -(test.setup_ticks + 2)
    info = %{info | at: at, record: record, error: error, ticks: ticks}
    {tries, passes} = Map.get(state.reports, info.report, {0, 0})
    state = %{state | reports: Map.put(state.reports, info.report, {tries + 1, passes})}
    state |> put(info) |> forced()
  end

  # What is to be let go of is known to whoever cleans up, too.
  defp forced(state) do
    case TestWorld.forced() do
      [] -> state
      new -> remember(%{state | forced: new ++ state.forced})
    end
  end

  defp release(state) do
    TestWorld.release(state.forced)
    remember(%{state | forced: []})
  end

  defp put(state, info), do: %{state | infos: Map.put(state.infos, info.key, info)}

  # ---- Environments ----

  # Each part's own way back goes ahead of those before it.
  defp set_up(state, environment, dimension) do
    environment
    |> GameTests.environment()
    |> Enum.reduce(state, fn {kind, facts}, state ->
      {act, undo} = part(kind, facts, dimension)
      state = remember(%{state | undo: [undo | state.undo]})
      act.()
      state
    end)
  end

  defp restore(%{undo: []} = state), do: state

  defp restore(state) do
    Enum.each(state.undo, & &1.())
    remember(%{state | undo: []})
  end

  defp settle(state), do: state |> restore() |> release()

  defp remember(%{undo: [], forced: []} = state) do
    TestRuns.undo(nil)
    state
  end

  defp remember(%{undo: undo, forced: forced} = state) do
    TestRuns.undo(fn ->
      Enum.each(undo, & &1.())
      TestWorld.release(forced)
    end)

    state
  end

  defp part("clock_time", %{"clock" => clock, "time" => time}, _dimension) do
    before = Map.get(Clock.ticks(), clock, 0)
    {fn -> configure({clock, :ticks, time}) end, fn -> configure({clock, :ticks, before}) end}
  end

  defp part("difficulty", %{"difficulty" => name}, _dimension) do
    {%{level: before}, _} = Clock.difficulty()

    {fn -> configure({:difficulty, Map.fetch!(@levels, name), true}) end,
     fn -> configure({:difficulty, before, true}) end}
  end

  defp part("game_rules", %{"rules" => rules}, _dimension) do
    rules =
      for {name, value} <- rules,
          rule = name |> String.replace_prefix("minecraft:", "") |> GameRules.find(),
          rule != nil do
        before = GameRules.get(rule)
        {rule, if(is_boolean(before), do: value not in [0, false], else: value), before}
      end

    {fn -> for {rule, value, _} <- rules, do: GameRules.set(rule, value) end,
     fn -> for {rule, _, before} <- rules, do: GameRules.set(rule, before) end}
  end

  defp part("weather", %{"weather" => kind}, _dimension) do
    now = Clock.snapshot().weather

    before =
      cond do
        now.raining and now.thundering -> :thunder
        now.raining -> :rain
        true -> :clear
      end

    kind = Map.fetch!(%{"clear" => :clear, "rain" => :rain, "thunder" => :thunder}, kind)

    {fn -> configure({:weather, kind, 100_000}) end,
     fn -> configure({:weather, before, 100_000}) end}
  end

  defp part("function", facts, dimension),
    do:
      {fn -> function(facts["setup"], dimension) end,
       fn -> function(facts["teardown"], dimension) end}

  defp part("timeline_attributes", %{"timelines" => names}, dimension) do
    before = Attributes.added(dimension)
    added = Attributes.changed_by(names)
    {fn -> Spawning.add(dimension, added) end, fn -> Spawning.add(dimension, before) end}
  end

  defp configure(operation), do: Clock.configure(operation)

  defp function(nil, _dimension), do: :ok

  defp function(id, dimension) do
    case Functions.get(id) do
      nil ->
        Logger.error("Test Batch failed for non-existent function #{id}")

      function ->
        Functions.run(function, %{Source.console() | level: 2, silent: true, dimension: dimension})
    end
  end

  # ---- Ticks ----

  defp live(state, keys), do: living(%{state | tick: nil}, keys)

  defp living(state, keys) do
    waiting = Enum.reject(keys, &state.infos[&1].done)

    cond do
      state.halt and Enum.any?(keys, &(state.infos[&1].done and state.infos[&1].error != nil)) ->
        {:halted, state}

      waiting == [] ->
        {:done, state}

      true ->
        tick = next_tick()
        passed = if state.tick, do: max(tick - state.tick, 1), else: 1
        state = ticked(%{state | tick: tick}, waiting, passed)
        living(state, keys)
    end
  end

  # The game's next tick; a run that is behind takes the ticks it missed at once.
  defp next_tick do
    receive do
      :stop -> throw(:stopped)
      {:game_tick, tick} -> latest(tick)
    end
  end

  defp latest(tick) do
    receive do
      {:game_tick, later} -> latest(later)
    after
      0 -> tick
    end
  end

  # `GameTestInfo.tick` of each.
  defp ticked(state, keys, passed) do
    infos = for key <- keys, do: state.infos[key] |> advance(passed) |> start(state.tick)

    said =
      infos
      |> Enum.filter(&looks?(&1, passed))
      |> Enum.group_by(& &1.dimension, &{&1.key, box(&1)})
      |> Enum.flat_map(fn {dimension, boxes} ->
        TestWorld.blocks(dimension, boxes, state.tick)
      end)
      |> Enum.group_by(&elem(&1, 0))

    Enum.reduce(infos, state, fn info, state ->
      info = info |> look(looks?(info, passed), Map.get(said, info.key, [])) |> expire()
      state = put(state, info)
      if info.done, do: ended(state, info), else: state
    end)
  end

  defp box(info), do: TestInstance.structure_box(info.at, info.record, info.test)

  defp advance(%{error: error} = info, passed) when error != nil,
    do: %{info | done: true, ticks: info.ticks + passed}

  defp advance(%{started: nil} = info, passed), do: %{info | ticks: min(info.ticks + passed, 0)}
  defp advance(info, passed), do: %{info | ticks: info.ticks + passed}

  # `startTest`.
  defp start(%{ticks: 0, started: nil, done: false} = info, tick) do
    TestWorld.change(info.dimension, info.at, %{status: :running, error: nil})
    info = %{info | started: System.monotonic_time(:millisecond)}

    case info.test.run do
      {:function, "minecraft:always_pass"} -> %{info | done: true}
      {:function, id} -> %{info | error: plain("Trying to access missing test function: #{id}")}
      :blocks -> first(info, tick)
    end
  end

  defp start(info, _tick), do: info

  defp first(info, tick) do
    blocks = TestWorld.blocks(info.dimension, [{info.key, box(info)}], tick)

    case for {_, at, :start, _, _} <- blocks, do: at do
      [at] ->
        TestWorld.begin(info.dimension, at)
        %{info | looking: true}

      [] ->
        %{info | error: at_tick(missing("start"), 0)}

      _ ->
        text = Text.translatable("test_block.error.too_many", [mode("start")])
        %{info | error: at_tick(text, 0)}
    end
  end

  defp mode(name), do: Text.translatable("test_block.mode.#{name}")
  defp missing(name), do: Text.translatable("test_block.error.missing", [mode(name)])

  # It looks at its blocks every tick before its last (`onEachTick`).
  defp looks?(%{looking: looking} = info, passed),
    do: looking and info.ticks - passed + 1 < info.test.max_ticks

  defp look(info, false, _blocks), do: info

  defp look(info, true, blocks) do
    tick = min(info.ticks, info.test.max_ticks - 1)
    accepting = for {_, _, :accept, triggered, _} <- blocks, do: triggered

    failing =
      for({_, {x, y, z}, :fail, true, message} <- blocks, do: {{z, y, x}, message}) |> Enum.sort()

    cond do
      accepting == [] -> %{info | error: at_tick(missing("accept"), tick)}
      true in accepting -> if info.error, do: info, else: %{info | done: true}
      failing != [] -> %{info | error: at_tick(Text.literal(elem(hd(failing), 1)), tick)}
      true -> info
    end
  end

  defp expire(%{ticks: ticks, test: %{max_ticks: most}} = info) when ticks > most do
    if info.done and info.error == nil do
      info
    else
      text = Text.translatable("test.error.timeout.no_result", [most])
      %{info | error: plain(Render.string(text))}
    end
  end

  defp expire(info), do: info

  # What went wrong, as players are told and as the block shows it.
  defp at_tick(text, tick) do
    text = Text.translatable("test.error.tick", [text, tick])
    %{message: Render.string(text), shown: text}
  end

  defp plain(message), do: %{message: message, shown: {:string, message}}

  # ---- Reports ----

  defp ended(state, info) do
    if info.error == nil, do: TestWorld.discard(info.dimension, box(info), 1)
    state = if info.error, do: failed(state, info), else: passed(state, info)

    if info.error,
      do: TestRuns.fail(info.test.id),
      else: TestWorld.open(info.dimension, info.at, info.record)

    state = %{state | dimensions: Enum.uniq(state.dimensions ++ [info.dimension])}
    if Enum.all?(state.order, &state.infos[&1].done), do: summary(state)
    state
  end

  defp passed(state, %{test: test, retry: {asked, _}} = info) do
    {tries, passes} = state.reports[info.report]
    report = {tries, passes + 1}
    state = %{state | reports: Map.put(state.reports, info.report, report)}

    cond do
      asked != 1 ->
        succeeded(info, retried(info, report, "passed"))
        retry(state, info, report)

      test.max_attempts <= 1 ->
        succeeded(info, "#{test.id} passed! (#{elapsed(info)}ms / #{info.ticks}gameticks)")
        state

      passes + 1 >= test.required_successes ->
        succeeded(info, "#{test.id} passed #{passes + 1} times of #{tries} attempts.")
        state

      true ->
        say(
          "green",
          "Flaky test #{test.id} succeeded, attempt: #{tries} successes: #{passes + 1}"
        )

        again(state, info)
    end
  end

  defp failed(state, %{test: test, error: error, retry: {asked, _}} = info) do
    {tries, passes} = report = state.reports[info.report]

    cond do
      test.max_attempts <= 1 ->
        broke(info, error.message, error.shown)

        if asked != 1 do
          say("red", retried(info, report, "failed"))
          retry(state, info, report)
        else
          state
        end

      test.max_attempts - tries + passes >= test.required_successes ->
        flaked(test, tries, passes)
        again(state, info)

      true ->
        flaked(test, tries, passes)

        broke(
          info,
          "Not enough successes: #{passes} out of #{tries} attempts. Required successes: " <>
            "#{test.required_successes}. max attempts: #{test.max_attempts}. " <>
            "cause: #{error.message}",
          Text.literal(error.message)
        )

        state
    end
  end

  defp flaked(test, tries, passes) do
    more =
      if test.required_successes > 1,
        do: ", successes: #{passes} (#{test.required_successes} required)",
        else: ""

    say("yellow", "Flaky test #{test.id} failed, attempt: #{tries}/#{test.max_attempts}#{more}")
  end

  defp succeeded(info, text) do
    TestWorld.change(info.dimension, info.at, %{status: :finished, error: nil})
    say("green", text)
  end

  defp broke(%{test: test} = info, message, shown) do
    TestWorld.change(info.dimension, info.at, %{status: :finished, error: shown})
    optional = if test.required, do: "", else: "(optional) "
    say(if(test.required, do: "red", else: "yellow"), "#{optional}#{test.id} failed! #{message}")
  end

  defp say(color, text),
    do:
      PlayerList.broadcast({:chat, text |> Text.literal() |> Text.color(color) |> Text.encode()})

  # `RetryOptions`: fewer than one try is as many as it takes.
  defp retried(%{retry: {asked, _}} = info, {tries, passes}, how) do
    four = &(&1 |> Integer.to_string() |> String.pad_leading(4))
    left = if asked < 1, do: "", else: ", Left: #{four.(asked - tries)}"

    String.pad_trailing(
      "[Run: #{four.(tries)}, Ok: #{four.(passes)}, Fail: #{four.(tries - passes)}#{left}]",
      53
    ) <> "#{info.test.id} #{how}! #{elapsed(info)}ms"
  end

  defp retry(state, %{retry: {asked, halt}} = info, {tries, passes}) do
    if (asked < 1 or tries < asked) and (tries == passes or not halt),
      do: again(state, info),
      else: state
  end

  # `copyReset`.
  defp again(state, info) do
    next = info(info.test, info.dimension, info.turn, info.at, info.retry)
    next = %{next | report: info.report}
    state = put(state, next)
    %{state | order: state.order ++ [next.key], again: [next.key | state.again]}
  end

  defp elapsed(%{started: nil}), do: 0
  defp elapsed(%{started: started}), do: System.monotonic_time(:millisecond) - started

  # `TestSummaryDisplayer`.
  defp summary(%{source: source} = state) do
    failed = for key <- state.order, info = state.infos[key], info.error != nil, do: info
    {required, optional} = Enum.split_with(failed, & &1.test.required)
    text = Text.translatable("commands.test.summary", [length(state.order)])
    Feedback.success(source, Text.color(text, "white"))

    if required == [] do
      text = Text.translatable("commands.test.summary.all_required_passed")
      Feedback.success(source, Text.color(text, "green"))
    else
      Feedback.failure(
        source,
        Text.translatable("commands.test.summary.failed", [length(required)])
      )
    end

    if optional != [] do
      text = Text.translatable("commands.test.summary.optional_failed", [length(optional)])
      Feedback.system(source, text)
    end

    Tests.show_places(source, state.dimensions)
  end
end
