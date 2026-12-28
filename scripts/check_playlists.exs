# VMC-110: a live section's jukebox under containers against vanilla's own
# (`PotJukeboxOracle playlists`): after each step its state, disc, song, playlist
# and the container's slots, and what it told: level and game events, notes and
# discs popped out.
Code.require_file("test/support/client.ex")

defmodule Check.Playlists do
  alias Valimc.Blocks.Jukebox
  alias Valimc.Data.Blocks
  alias Valimc.Protocol.{Data, ItemStack, Particles, Wire}
  alias Valimc.World.{BlockBatch, GameEvents, Region, Section}
  alias Valimc.World.Section.Jukeboxes

  @at {40, 70, 40}
  @above {40, 71, 40}
  @beside {39, 71, 40}
  @particles Data.id(:play, :clientbound, "level_particles")
  @note Particles.id("minecraft:note")

  def stack(nil), do: nil

  def stack([name, count, _]),
    do: ItemStack.new(String.replace_prefix(name, "minecraft:", ""), count)

  @doc "A fresh jukebox alone."
  def fresh(state) do
    state
    |> emptied(true)
    |> set(%{@at => 0, @above => 0, @beside => 0})
    |> set(%{@at => Blocks.default_state("jukebox")})
  end

  @doc "One step, in the group's process: what is done, then the tick."
  def step(owner, did) do
    state = cover(owner, did)
    [{key, %{resource: section}}] = Map.to_list(state.sections)
    # A chunk that ticks.
    section = put_in(section.tickets.simulated, MapSet.new([{2, 2}]))
    before = section.entities
    Process.put({GameEvents, :index}, %{cells: near(), moving: %{}})
    __MODULE__.mark(true)
    section = section |> act(did) |> Jukeboxes.tick()
    __MODULE__.mark(nil)
    Process.delete({GameEvents, :index})
    GameEvents.take()
    entry = section.containers.entries[@at]
    held = section.containers.entries[@above]

    out =
      for {id, entry} <- section.entities.store.entries,
          not is_map_key(before.store.entries, id),
          do: entry

    result = %{
      state: Section.read_block(section, @at),
      disc: elem(entry.slots, 0),
      ticks: if(entry.song, do: elem(entry.song, 1), else: -1),
      playlist: entry.playlist || -1,
      slots: if(held, do: Tuple.to_list(held.slots), else: []),
      power: section.comparators[@at] == 15,
      out: for(e <- out, do: {e.stack, height(e)})
    }

    send(Process.get(:check), {:stepped, result})
    put_in(state.sections[key].resource, %{section | entities: before})
  end

  # Above the middle of the container, or somewhere over the jukebox.
  defp height(%{entity: %{x: x, y: y, z: z}}),
    do: if({x, z} == {40.5, 40.5}, do: {:over, y - 70}, else: y - 70)

  # A chest's half needs its other.
  defp cover(state, ["cover", block, slots]) do
    half = Map.new(Blocks.properties(block))["type"] == "left"

    beside =
      if half,
        do: Blocks.state("chest", Map.new(Blocks.properties(block)) |> Map.put("type", "right")),
        else: 0

    [{key, %{resource: section}}] = Map.to_list(state.sections)
    before = Section.read_block(section, @above)
    state = state |> emptied() |> set(%{@above => 0, @beside => 0})
    state = set(state, %{@above => block, @beside => beside})
    [{_, %{resource: section}}] = Map.to_list(state.sections)

    section =
      if slots == [] do
        section
      else
        slots = slots |> Enum.map(&stack/1) |> List.to_tuple()
        put_in(section.containers.entries[@above].slots, slots)
      end

    # The jukebox hears of it.
    {%{} = section, _} = Section.Rules.rule_run(section, %{changes: %{@above => before}})
    put_in(state.sections[key].resource, section)
  end

  defp cover(state, _did), do: state

  # A block with something in it stays.
  defp emptied(state, all? \\ false) do
    [{key, %{resource: section}}] = Map.to_list(state.sections)

    entries =
      Map.new(section.containers.entries, fn
        {@at, entry} when not all? -> {@at, entry}
        {at, entry} -> {at, %{entry | slots: Tuple.duplicate(nil, tuple_size(entry.slots))}}
      end)

    put_in(state.sections[key].resource, put_in(section.containers.entries, entries))
  end

  defp act(section, ["use", held]) do
    case Jukebox.use(Section.read_block(section, @at), stack(held), :main) do
      {:insert, disc} -> ok(Jukeboxes.insert(section, @at, disc))
      :eject -> ok(Jukeboxes.pop(section, @at))
      :pass -> section
    end
  end

  defp act(section, ["slot", slot, item]),
    do: update_in(section.containers.entries[@above].slots, &put_elem(&1, slot, stack(item)))

  defp act(section, ["at", ticks]),
    do: update_in(section.containers.entries[@at].song, fn {id, _} -> {id, ticks} end)

  defp act(section, _did), do: section
  defp ok({:ok, section}), do: section

  defp near, do: Map.new(for(x <- 1..3, y <- 3..5, z <- 1..3, do: {x, y, z}), &{&1, [ear()]})
  defp ear, do: {{nil, @at}, @at, 256, nil}

  def set(state, cells) do
    [{_, %{resource: %{epoch: epoch, revision: revision}}}] = Map.to_list(state.sections)
    {:ok, batch} = BlockBatch.prepare(cells)
    message = {:set_blocks, epoch, revision, batch}
    {:reply, {:ok, _}, state} = Region.handle_call(message, {self(), make_ref()}, state)
    state
  end

  def mark(_on), do: :ok

  def trace(pid) do
    for mfa <- [{__MODULE__, :mark, 1}, {GameEvents, :emit_at, 4}, {Valimc.World, :publish, 2}],
        {:module, _} = Code.ensure_loaded(elem(mfa, 0)),
        do: 1 = :erlang.trace_pattern(mfa, [{:_, [], []}], [:local])

    :erlang.trace(pid, true, [:call])
  end

  def told(pid), do: told(pid, :erlang.trace_delivered(pid), false, [])

  defp told(pid, ref, on, rows) do
    receive do
      {:trace, ^pid, :call, {__MODULE__, :mark, [now]}} -> told(pid, ref, now == true, rows)
      {:trace, ^pid, :call, _} when not on -> told(pid, ref, on, rows)
      {:trace, ^pid, :call, {_, f, args}} -> told(pid, ref, on, rows ++ rows(f, args))
      {:trace_delivered, ^pid, ^ref} -> Enum.sort(rows)
    end
  end

  defp rows(:emit_at, [name, _, _, _]), do: [["game_event", "minecraft:#{name}"]]

  defp rows(:publish, [_, {:level_events, events}]),
    do: for({@at, type, data} <- events, do: ["level_event", type, data])

  defp rows(:publish, [_, {:sound, _, _, {@particles, payload}}]) do
    {@note, rest} = payload |> IO.iodata_to_binary() |> Wire.take_varint()
    <<_::16, _::float-64, y::float-64, _::binary>> = rest
    [["note", Float.round(y - 70, 4)]]
  end

  defp rows(:publish, _), do: []

  @doc "Vanilla's rows, a dropped disc's apart."
  def theirs(events) do
    rows =
      for [kind | rest] = row <- events, kind != "drop" do
        if kind == "particles", do: ["note", Float.round(Enum.at(rest, 2), 4)], else: row
      end

    Enum.sort(rows)
  end

  def dropped(events) do
    for ["drop", x, y, z, item] <- events,
        do: {stack(item), if({x, z} == {0.5, 0.5}, do: {:over, y}, else: y)}
  end
end

alias Check.Playlists, as: P

[filename] = System.argv()
scenes = JSON.decode!(File.read!(filename))["playlists"]
base = Path.join(System.tmp_dir!(), "valimc-playlists-#{System.pid()}")
System.at_exit(fn _ -> File.rm_rf(base) end)

for {key, value} <- [
      world_path: base,
      port: 0,
      generator: :flat,
      region_ticks: :manual,
      random_tick_speed: 0,
      console: false
    ],
    do: Application.put_env(:valimc, key, value)

{:ok, _} = Application.ensure_all_started(:valimc)
Logger.configure(level: :error)
{:ok, {pid, _}} = Valimc.World.owner({:overworld, 0, 0})
parent = self()

:sys.replace_state(pid, fn state ->
  Process.put(:check, parent)
  state
end)

P.trace(pid)

for {scene, n} <- Enum.with_index(scenes) do
  :sys.replace_state(pid, &P.fresh/1, :infinity)

  for {row, step} <- Enum.with_index(scene) do
    :sys.replace_state(pid, &P.step(&1, row["did"]), :infinity)

    ours =
      receive do
        {:stepped, result} -> result
      end

    round = fn
      {:over, y} -> {:over, Float.round(y * 1.0, 4)}
      y -> Float.round(y * 1.0, 4)
    end

    got =
      ours
      |> Map.put(:told, P.told(pid))
      |> Map.update!(:out, &for({stack, y} <- &1, do: {stack, round.(y)}))

    want = %{
      state: row["state"],
      disc: P.stack(row["disc"]),
      ticks: row["ticks"],
      playlist: row["playlist"],
      slots: Enum.map(row["slots"], &P.stack/1),
      power: row["ticks"] >= 0,
      out: for({stack, y} <- P.dropped(row["events"]), do: {stack, round.(y)}),
      told: P.theirs(row["events"])
    }

    for {key, value} <- want, got[key] != value do
      IO.puts("scene #{n} step #{step} #{inspect(row["did"], limit: 60)}: #{key}")

      IO.puts(
        "  ours:    #{inspect(got[key], limit: 80)}\n  vanilla: #{inspect(value, limit: 80)}"
      )

      File.rm_rf(base)
      System.halt(1)
    end
  end
end

IO.puts("PASS: #{length(scenes)} jukeboxes under containers as vanilla plays them")
