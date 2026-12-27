# VMC-100: the tick of one group alone, in seconds instead of minutes. It
# boots a copy of a world a swarm run kept (`bench/swarm.py run apart --keep`),
# lets its players join again where they were, over loopback, and steps their
# group as fast as it goes. Mobs, blocks and views are those of the run, so
# what is quicker here is quicker there; compare servers with `bench/swarm.py`.
#
#   MIX_ENV=bench mix run --no-start bench/group_tick.exs WORLD [TICKS]
#
# `CALLS=1` samples the group's stack instead: the time in each function.
# `LOOK=FILE` first hands the group's state to the function FILE evaluates to.
Code.require_file("test/support/client.ex")

defmodule Bench.GroupTick do
  alias Valimc.Data.ProfileWork
  alias Valimc.Player.Storage
  alias Valimc.Protocol.{Data, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.World.Region

  def boot(world) do
    for {key, value} <- [
          world_path: world,
          port: 0,
          generator: :vanilla,
          default_game_mode: :survival,
          view_distance: 10,
          simulation_distance: 10,
          region_ticks: :manual,
          profile_sample_every: 1,
          console: false,
          encrypt_login: false,
          online_mode: false
        ],
        do: Application.put_env(:valimc, key, value)

    Logger.configure(level: :warning)
    _ = Application.load(:valimc)
    for module <- Application.spec(:valimc, :modules), do: Code.ensure_loaded!(module)
    {:ok, _} = Application.ensure_all_started(:valimc)
  end

  def join(parent, name) do
    {uuid, client} = Client.configure(name)
    settings = [Wire.string("en_us"), <<10::signed-8, 0, 1, 0x7F, 1, 0, 1, 0>>]
    client = Client.send_packet(client, :configuration, "client_information", settings)
    client = Client.send_packet(client, :configuration, "finish_configuration", <<>>)
    {_, client} = Client.await(client, :play, "login")
    client = Client.send_packet(client, :play, "player_loaded", <<>>)
    send(parent, {:joined, uuid})
    read(client)
  end

  # What it is sent is answered and otherwise dropped.
  defp read(client) do
    {id, payload, client} = Client.read(client)
    name = Data.name(:play, :clientbound, id)
    if name == "disconnect", do: raise("disconnected: #{inspect(payload)}")
    read(Client.auto_reply(client, :play, name, payload))
  end

  # The one group of all `uuids`, its views loaded.
  def group(uuids, tries \\ 2400) do
    hosts = uuids |> Enum.map(&Storage.host/1) |> Enum.uniq()

    state =
      case hosts do
        [pid] when is_pid(pid) -> {pid, :sys.get_state(pid, 60_000)}
        _ -> nil
      end

    case state do
      {pid, %{sections: sections, players: players}}
      when map_size(players) == length(uuids) and map_size(sections) > 1 ->
        key = sections |> Map.keys() |> hd()
        {{pid, sections[key].resource.epoch}, map_size(sections)}

      _ when tries == 0 ->
        raise("no single group: #{inspect(hosts)}")

      _ ->
        for pid <- hosts, is_pid(pid), do: step(pid)
        Process.sleep(25)
        group(uuids, tries - 1)
    end
  end

  # A group that has no section yet has nothing to step.
  defp step(pid) do
    for {_, section} <- pid |> :sys.get_state(60_000) |> Map.fetch!(:sections) |> Enum.take(1),
        do: Region.step({pid, section.resource.epoch}, 1)
  catch
    :exit, _ -> :merged
  end

  # Ten at a time: a step ends with a commit, which a live group makes far
  # less often than it ticks.
  @batch 10

  @doc "Runs `n` ticks: what each ten took, in microseconds a tick."
  def ticks(owner, n) do
    for _ <- 1..div(n, @batch) do
      {us, {:ok, _}} = :timer.tc(fn -> Region.step(owner, @batch) end)
      div(us, @batch)
    end
  end

  def work({pid, _}), do: Map.fetch!(ProfileWork.snapshot(), pid)

  @doc """
  Samples the group's stack until it is told to stop. A running process answers
  where it next yields, a native call at once, so a sample weighs the time since
  the one before.
  """
  def sampler(pid, last \\ now(), samples \\ []) do
    receive do
      {:stop, from} -> send(from, {:samples, samples})
    after
      0 ->
        case Process.info(pid, [:current_stacktrace, :status]) do
          [current_stacktrace: stack, status: _] ->
            now = now()
            sampler(pid, now, [{now - last, Enum.map(stack, &name/1)} | samples])

          nil ->
            sampler(pid, last, samples)
        end
    end
  end

  defp now, do: System.monotonic_time(:nanosecond)

  defp name({module, name, arity, at}),
    do: {"#{inspect(module)}.#{name}/#{arity}", at[:line] || 0}

  @doc "The share of samples with `key` of a frame on the stack, own and in all."
  def shares(samples, key) do
    total = samples |> Enum.map(&elem(&1, 0)) |> Enum.sum()
    own = weigh(for {weight, [top | _]} <- samples, do: {weight, key.(top)})

    all =
      weigh(
        for {weight, stack} <- samples,
            name <- stack |> Enum.map(key) |> Enum.uniq(),
            do: {weight, name}
      )

    for {name, count} <- all, do: {count / total, Map.get(own, name, 0) / total, name}
  end

  defp weigh(rows),
    do: Enum.reduce(rows, %{}, fn {n, name}, sums -> Map.update(sums, name, n, &(&1 + n)) end)
end

[world | rest] = System.argv()
ticks = String.to_integer(List.first(rest) || "200")
copy = Path.join(System.tmp_dir!(), "group-tick-#{System.unique_integer([:positive])}")
{_, 0} = System.cmd("cp", ["-R", world, copy])
System.at_exit(fn _ -> File.rm_rf!(copy) end)
started = System.monotonic_time(:millisecond)
Bench.GroupTick.boot(copy)
parent = self()
players = String.to_integer(System.get_env("PLAYERS", "20"))
for i <- 0..(players - 1), do: spawn_link(fn -> Bench.GroupTick.join(parent, "Swarm#{i}") end)

uuids =
  for _ <- 1..players do
    receive do
      {:joined, uuid} -> uuid
    end
  end

{owner, sections} = Bench.GroupTick.group(uuids)
_ = Bench.GroupTick.ticks(owner, 300)
ready = System.monotonic_time(:millisecond) - started
IO.puts("#{sections} sections, ready in #{ready} ms, process #{System.pid()}")

if look = System.get_env("LOOK") do
  Code.eval_file(look) |> elem(0) |> then(& &1.(:sys.get_state(elem(owner, 0))))
end

if System.get_env("CALLS") do
  :erlang.system_flag(:backtrace_depth, 60)
  sampler = spawn_link(fn -> Bench.GroupTick.sampler(elem(owner, 0)) end)
  samples = Bench.GroupTick.ticks(owner, ticks)
  send(sampler, {:stop, self()})

  stacks =
    receive do
      {:samples, stacks} -> stacks
    end

  ms = Enum.sum(samples) / length(samples) / 1000

  :io.format("tick ~.2f ms, ~p samples~n", [ms, length(stacks)])

  for {title, key, by} <- [
        {"own time", &elem(&1, 0), 1},
        {"in all", &elem(&1, 0), 0},
        {"lines", &"#{elem(&1, 0)}:#{elem(&1, 1)}", 0}
      ] do
    IO.puts("\n" <> title)

    stacks
    |> Bench.GroupTick.shares(key)
    |> Enum.sort_by(&elem(&1, by), :desc)
    |> Enum.take(String.to_integer(System.get_env("ROWS", "90")))
    |> Enum.each(fn {all, own, name} ->
      :io.format("~8.3f ms ~8.3f own  ~ts~n", [all * ms, own * ms, name])
    end)
  end
else
  before = Bench.GroupTick.work(owner)
  samples = Enum.sort(Bench.GroupTick.ticks(owner, ticks))
  now = Bench.GroupTick.work(owner)
  # A step is one callback of the recorder, however many ticks it runs.
  n = ticks
  tick = (now.sampled_ns - before.sampled_ns) / n / 1.0e6
  with_commits = Enum.sum(samples) / length(samples) / 1000

  :io.format("tick ~.2f ms; with commits ~.2f, best ~.2f~n", [
    tick,
    with_commits,
    hd(samples) / 1000
  ])

  {_, memory} = Process.info(elem(owner, 0), :memory)
  :io.format("mobs ~p, group memory ~p MiB~n", [now.workload.active_mobs, div(memory, 1_048_576)])

  for {phase, %{ns: ns, calls: calls}} <- now.phases do
    was = Map.get(before.phases, phase, %{ns: 0, calls: 0})
    {(ns - was.ns) / n / 1.0e6, (calls - was.calls) / n, phase}
  end
  |> Enum.sort(:desc)
  |> Enum.filter(&(elem(&1, 0) >= 0.02))
  |> Enum.each(fn {ms, count, phase} ->
    :io.format("~8.3f ms ~7.1f  ~p~n", [ms, count, phase])
  end)
end

if System.get_env("LOOK"), do: Process.sleep(String.to_integer(System.get_env("LINGER", "0")))
System.halt(0)
