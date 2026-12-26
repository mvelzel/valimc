# VMC-053q: the command scripts of `scripts/command_scripts/*.txt` give the
# results and messages vanilla's server gives (`CommandScriptOracle`). ValiMC
# runs the same commands from the same place in a world of its own.
#
#   mix run scripts/check_command_scripts.exs SCRIPTS.json
#
# Every message must be the same component: its translation, arguments and
# style. NBT text must be of the same tag, whatever order its names are in.
alias Valimc.Commands
alias Valimc.Commands.{BlockRuns, Datapacks, GameLoop, Source, TestRun, TestRuns}
alias Valimc.Data.NBT
alias Valimc.Menus.SlotRanges
alias Valimc.Text.{Reader, Render, Snbt}
alias Valimc.World.{GameTick, TickRate}

defmodule Same do
  @moduledoc "Components of the two servers, compared."

  def message?(ours, theirs), do: message?(ours, theirs, nil)

  # What a codec says of text that is not right is its own.
  defp message?(
         {:compound,
          %{"translate" => {:string, "argument.resource_or_id.failed_to_parse"} = key}},
         {:compound, %{"translate" => key}},
         _
       ),
       do: true

  # A translation's arguments are compared one by one; anything else by its
  # normal form.
  defp message?({:compound, a}, {:compound, b}, _) when is_map_key(a, "translate") do
    a["translate"] == b["translate"] and
      arguments?(
        NBT.items(a["with"] || {:list, {:end, []}}),
        NBT.items(b["with"] || {:list, {:end, []}})
      ) and
      siblings?(a, b) and
      style(Map.drop(a, ~w(with extra))) == style(Map.drop(b, ~w(with extra type)))
  end

  # What a message's siblings say, one by one; written NBT is nested otherwise.
  defp message?({:compound, a} = x, {:compound, b} = y, _)
       when is_map_key(a, "extra") and is_map_key(b, "extra") do
    (siblings?(a, b) and style(Map.delete(a, "extra")) == style(Map.drop(b, ~w(extra type)))) or
      plain(x) == plain(y) or same_nbt?(text(x), text(y))
  end

  defp message?(a, b, _), do: plain(a) == plain(b) or same_nbt?(text(a), text(b))

  # Who an entity is differs between the servers where no command said it.
  defp style(
         %{"insertion" => {:string, <<_::288>>}, "hover_event" => {:compound, hover}} = fields
       ) do
    hover = Map.delete(hover, "uuid")
    hover = Map.new(hover, fn {k, v} -> {k, plain(v)} end)
    fields |> Map.delete("insertion") |> Map.put("hover_event", hover)
  end

  defp style(fields), do: Map.new(fields, fn {k, v} -> {k, plain(v)} end)

  defp arguments?(a, b),
    do: length(a) == length(b) and Enum.all?(Enum.zip(a, b), fn {x, y} -> message?(x, y) end)

  defp siblings?(a, b) do
    [a, b] =
      for fields <- [a, b],
          do: Enum.reject(NBT.items(fields["extra"] || {:list, {:end, []}}), &(text(&1) == ""))

    arguments?(a, b)
  end

  # One shape of a component and of all it holds: a bare text is its string.
  defp text({:string, text}), do: text
  defp text({kind, value}) when kind in [:byte, :short, :int, :long], do: Integer.to_string(value)
  # JSON has one kind of decimal.
  defp text({kind, _} = decimal) when kind in [:float, :double],
    do: decimal |> Snbt.to_string() |> String.trim_trailing("f") |> String.trim_trailing("d")

  defp text({:compound, _} = component), do: Render.string(component)
  defp text(other), do: Snbt.to_string(other)

  defp plain({:compound, fields}) do
    fields = fields |> Map.delete("type") |> Map.new(fn {k, v} -> {k, plain(v)} end)
    if Map.keys(fields) == ["text"], do: fields["text"], else: {:compound, fields}
  end

  defp plain({:list, _} = list), do: list |> NBT.items() |> Enum.map(&plain/1)
  defp plain(other), do: text(other)

  defp same_nbt?(a, b) do
    with {:ok, a} <- tag(a), {:ok, b} <- tag(b), do: a == b, else: (_ -> false)
  end

  defp tag(text) do
    Valimc.Text.Error.catching(fn ->
      {tag, reader} = Snbt.parse(Reader.new(text))
      if Reader.can_read?(reader), do: Valimc.Text.Error.fail!("argument.nbt.trailing"), else: tag
    end)
  end

  def show(message), do: Snbt.to_string(message)

  # When a command block last said something is another time on each server.
  def timeless({:string, text}),
    do: {:string, Regex.replace(~r/\[\d\d:\d\d:\d\d\]/, text, "[time]")}

  def timeless({:compound, fields}),
    do: {:compound, Map.new(fields, fn {k, v} -> {k, timeless(v)} end)}

  def timeless({:list, _} = list), do: list |> NBT.items() |> Enum.map(&timeless/1) |> NBT.list()
  def timeless(tag), do: tag
end

defmodule Json do
  @moduledoc "The JSON of a component as its tag."
  def tag(nil), do: {:string, ""}
  def tag(text) when is_binary(text), do: {:string, text}
  def tag(true), do: {:byte, 1}
  def tag(false), do: {:byte, 0}
  def tag(number) when is_integer(number), do: {:int, number}
  def tag(number) when is_float(number), do: {:double, <<number::float-64>>}
  def tag(list) when is_list(list), do: NBT.list(Enum.map(list, &tag/1))
  def tag(map) when is_map(map), do: {:compound, Map.new(map, fn {k, v} -> {k, tag(v)} end)}
  alias Valimc.Data.NBT
end

defmodule Files do
  @moduledoc "Structure files of the two worlds, compared."
  alias Valimc.Data.NBT
  alias Valimc.Text.Snbt

  def read(id) do
    path =
      Path.join(Valimc.config(:world_path), "generated/" <> Valimc.Worldgen.OwnTemplates.path(id))

    with {:ok, bytes} <- File.read(path),
         {:ok, tag} <- NBT.read_compressed(bytes, :gzip, NBT.disk_limits()),
         do: tag,
         else: (_ -> nil)
  end

  # The entities of a box come in the order their sections hold them, and each
  # has an identity of its own. A frame turned with its structure hangs where
  # it faces; the yaw vanilla leaves it with is another turn's, which nothing reads.
  def normal({:compound, %{"entities" => entities} = fields}) do
    entities =
      for {:compound, entity} <- NBT.items(entities) do
        {:compound,
         Map.update!(entity, "nbt", fn {:compound, nbt} ->
           {:compound, Map.drop(nbt, ["UUID" | if(nbt["Facing"], do: ["Rotation"], else: [])])}
         end)}
      end

    {:compound, %{fields | "entities" => NBT.list(Enum.sort(entities))}}
  end

  def normal(other), do: other

  def difference({:compound, a}, {:compound, b}) do
    for {key, value} <- Map.merge(a, b), a[key] != b[key] do
      _ = value

      pairs =
        if match?({:list, _}, a[key]) and match?({:list, _}, b[key]),
          do: rows(a[key], b[key]),
          else: [{a[key], b[key]}]

      for {x, y} <- Enum.take(pairs, 3),
          do: "  #{key}\n    ValiMC  #{show(x)}\n    vanilla #{show(y)}\n"
    end
  end

  def difference(a, b), do: "  ValiMC #{show(a)}, vanilla #{show(b)}"

  defp rows(a, b) do
    {a, b} = {NBT.items(a), NBT.items(b)}
    most = max(length(a), length(b))
    pad = &(&1 ++ List.duplicate(nil, most - length(&1)))
    Enum.zip(pad.(a), pad.(b)) |> Enum.reject(fn {x, y} -> x == y end)
  end

  defp show(nil), do: "nothing"
  defp show(tag), do: Snbt.to_string(tag)
end

[scripts] = System.argv()
# Nobody plays here, for longer than a server waits before it stops its ticks.
Application.put_env(:valimc, :pause_when_empty_seconds, 0)

# Nobody ever joins: a server that paused for that would not step any more.
Application.put_env(:valimc, :pause_when_empty_seconds, 0)

%{"scripts" => scripts, "slots" => slots, "game_time" => game_time} =
  File.read!(scripts) |> JSON.decode!()

unless slots == Map.new(SlotRanges.names(:all), &{&1, SlotRanges.slots(&1)}),
  do: raise("the slot ranges are not vanilla's")

source = %{Source.rcon() | name: "Server", position: {8.5, 100.0, 8.5}, dimension: :overworld}

checker = self()

# Runs a command and names what its source hears, which `heard` collects.
start = fn command ->
  ref = make_ref()

  %{source | sink: {:components, checker, ref}}
  |> Source.with_callback(fn success, result -> send(checker, {ref, [success, result]}) end)
  |> Commands.run(command)

  ref
end

collect = fn collect, ref, acc ->
  receive do
    {^ref, message} -> collect.(collect, ref, [message | acc])
  after
    0 -> Enum.reverse(acc)
  end
end

heard = fn ref -> Enum.split_with(collect.(collect, ref, []), &is_list/1) end
run = fn command -> command |> start.() |> heard.() end

for command <- [
      "tick freeze",
      "gamerule spawn_mobs false",
      "gamerule advance_time false",
      "gamerule advance_weather false",
      "forceload add -32 -32 47 47"
    ],
    do: run.(command)

# The forced chunks load in the background.
loaded = fn loaded, tries ->
  {results, _} = run.("execute positioned 47 100 47 run setblock -32 100 -32 air")
  {_, messages} = run.("setblock 47 100 47 air")

  waiting =
    Enum.any?(messages, &(Render.string(&1) == "That position is not loaded")) or results == []

  if waiting do
    if tries == 0, do: raise("the chunks did not load")
    Process.sleep(50)
    loaded.(loaded, tries - 1)
  end
end

loaded.(loaded, 600)

# The oracle's world has the packs, and what they add to registries, from its start.
packs = Path.join(Valimc.config(:world_path), "datapacks")
File.cp_r!("scripts/command_scripts/packs", packs)
tags = Datapacks.tags_at_start!(Valimc.config(:world_path))
Valimc.Data.Tags.publish(Valimc.Data.Tags.prepare(tags))
:ok = Supervisor.terminate_child(Valimc.PlayersSupervisor, Datapacks)
{:ok, _} = Supervisor.restart_child(Valimc.PlayersSupervisor, Datapacks)

# How much later the game time of ValiMC's world is than vanilla's.
later = GameTick.current() - game_time

# One tick of the frozen game, and what the server itself runs in it.
idle = fn idle ->
  if :sys.get_state(GameLoop).task != nil or BlockRuns.busy?() do
    Process.sleep(1)
    idle.(idle)
  end
end

# A run of tests (VMC-053r7) places what it tests and looks at it in a process of its own:
# until it waits for the next tick.
settled = fn settled ->
  case :sys.get_state(TestRuns, 60_000).run do
    nil ->
      :ok

    %{pid: pid} ->
      waits? =
        Process.info(pid, [:current_function, :message_queue_len]) ==
          [current_function: {TestRun, :next_tick, 0}, message_queue_len: 0]

      unless waits? do
        Process.sleep(1)
        settled.(settled)
      end
  end
end

reached = fn reached, tick ->
  if GameTick.current() < tick do
    Process.sleep(1)
    reached.(reached, tick)
  end
end

# The groups the scripts build in run a tick later than the clock says it: what
# each one's last was.
sections = for x <- -1..0, z <- -1..0, do: {:overworld, x, z}

ticks = fn ->
  for section <- sections do
    {:ok, {pid, _}} = Valimc.World.existing_owner(section)
    :sys.get_state(pid, 30_000).tick_clock.tick
  end
end

ran = fn ran, before ->
  if Enum.any?(Enum.zip(before, ticks.()), fn {was, now} -> now <= was end) do
    Process.sleep(2)
    ran.(ran, before)
  end
end

step = fn ->
  tick = GameTick.current() + 1
  before = ticks.()
  TickRate.step(1)
  reached.(reached, tick)
  ran.(ran, before)
  Process.sleep(10)
  idle.(idle)
  settled.(settled)
end

# `/schedule` tells and returns the game time.
moved = fn
  results, [{:compound, %{"translate" => {:string, "commands.schedule.created" <> _}} = said}] ->
    [id, ticks, {:int, at}] = NBT.items(said["with"])
    said = {:compound, %{said | "with" => NBT.list([id, ticks, {:int, at + later}])}}
    {for([success, result] <- results, do: [success, result + later]), [said]}

  results, messages ->
    {results, messages}
end

only = System.get_env("SCRIPT")

# What a command says comes also after it, from a run of tests it began: every command is
# judged when all are done.
{said, failures} =
  for {name, rows} <- Enum.sort(scripts),
      only in [nil, "", name],
      row <- rows,
      reduce: {[], []} do
    {said, failures} when is_map_key(row, "step") ->
      for _ <- 1..row["step"], do: step.()
      {said, failures}

    # A structure block's button, and a structure's file (VMC-054c): the file
    # an entity's own identity and what is random of it aside.
    {said, failures} when is_map_key(row, "press") ->
      at = List.to_tuple(row["at"])
      want = row["said"]

      case Valimc.Commands.Structures.press(source, String.to_atom(row["press"]), at) do
        {^want, _} ->
          {[:same | said], failures}

        other ->
          failure = "#{name}: #{row["press"]} #{inspect(at)}: #{want}, not #{inspect(other)}"
          {[:differs | said], [failure | failures]}
      end

    {said, failures} when is_map_key(row, "file") ->
      theirs = row["nbt"] && Files.normal(Snbt.parse(Reader.new(row["nbt"])) |> elem(0))
      ours = Files.normal(Files.read(row["file"]))

      if ours == theirs,
        do: {[:same | said], failures},
        else:
          {[:differs | said],
           ["#{name}: file #{row["file"]}\n#{Files.difference(ours, theirs)}" | failures]}

    {said, failures} ->
      ref = start.(row["command"])
      settled.(settled)
      {[{name, row, ref} | said], failures}
  end

failures =
  for {{name, row, ref}, number} <- said |> Enum.reverse() |> Enum.with_index(1),
      %{"command" => command, "results" => results, "messages" => messages} = row,
      {ours, said} = heard.(ref),
      {results, want} = moved.(results, Enum.map(messages, &Json.tag/1)),
      [said, want] = for(list <- [said, want], do: Enum.map(list, &Same.timeless/1)),
      ours != results or length(said) != length(want) or
        not Enum.all?(Enum.zip(said, want), fn {a, b} -> Same.message?(a, b) end),
      reduce: failures do
    failures ->
      failure = """
      #{name}: #{command} (command #{number})
        vanilla #{inspect(results)}
      #{Enum.map_join(want, "\n", &("    " <> Same.show(&1)))}
        ValiMC  #{inspect(ours)}
      #{Enum.map_join(said, "\n", &("    " <> Same.show(&1)))}
      """

      [failure | failures]
  end

count = length(said)

if failures != [] do
  failures = Enum.reverse(failures)
  failures |> Enum.take(String.to_integer(System.get_env("SHOW", "25"))) |> Enum.each(&IO.puts/1)
  IO.puts("FAIL: #{length(failures)} of #{count} commands differ from vanilla's")
  System.halt(1)
end

IO.puts("PASS: #{count} commands gave vanilla's results and messages")
