# VMC-100: what a crowd costs the one group it stands in, in a minute. PLAYERS
# clients join a flat world over loopback, two blocks apart, and walk in
# circles at twenty packets a second, as `together` of `bench/swarm.py` has
# them; what they are sent they drop unread. The group ticks on its own timer,
# and its recorder (`Valimc.Data.ProfileWork`) tells how long it worked: for a
# tick, everything it did in a twentieth of a second. Compare the best second
# where the machine is not quiet, or the instructions. The cores are the whole
# VM's, the clients' too.
#
#   MIX_ENV=bench mix run --no-start bench/crowd.exs [PLAYERS] [SECONDS]
#
# `HEAP=WORDS` gives the group another young heap than the server does.
# `CALLS=1` samples the group's stack instead: the time in each function, a tick,
# or with `BY=reductions` its reductions, which do not depend on the core;
# `SAMPLES=FILE` keeps the samples, as an Erlang term. `MEMORY=1` tells which processes and tables
# hold the memory.
Code.require_file("test/support/client.ex")
Code.require_file("stack_sampler.exs", __DIR__)

defmodule Bench.Crowd do
  alias Valimc.Data.ProfileWork
  alias Valimc.Player.State, as: PlayerState
  alias Valimc.Player.Storage
  alias Valimc.Protocol.{Data, Wire}
  alias Valimc.TestClient, as: Client

  @spacing 2
  @radius 1.0
  # 4.3 blocks a second round the circle.
  @turn 4.3 / 20 / @radius

  def boot(world) do
    for {key, value} <- [
          world_path: world,
          port: 0,
          generator: :vanilla,
          level_type: "minecraft:flat",
          default_game_mode: :survival,
          view_distance: 10,
          simulation_distance: 10,
          console: false,
          encrypt_login: false,
          online_mode: false,
          max_players: 10_000
        ],
        do: Application.put_env(:valimc, key, value)

    if words = System.get_env("HEAP"),
      do: Application.put_env(:valimc, :region_min_heap_words, String.to_integer(words))

    Logger.configure(level: :warning)
    _ = Application.load(:valimc)
    for module <- Application.spec(:valimc, :modules), do: Code.ensure_loaded!(module)
    {:ok, _} = Application.ensure_all_started(:valimc)
  end

  def name(i), do: "Crowd#{i}"

  # Player `i` of `n` on their square, saved there before its first login.
  def seed(base, i, n) do
    side = ceil(:math.sqrt(n))
    place = &((&1 - (side - 1) / 2) * @spacing + 0.5)
    pose = %{x: place.(rem(i, side)), y: -60.0, z: place.(div(i, side)), yaw: 0.0, pitch: 0.0}
    uuid = Valimc.Data.UUID.offline(name(i))

    player =
      Map.merge(pose, %{
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

    saved = PlayerState.capture(player, %Valimc.Menus.Inventory{})
    {:ok, bytes} = PlayerState.encode(uuid, saved)
    path = Storage.path(base, uuid)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
    {uuid, pose}
  end

  def join(parent, i, pose) do
    {_, client} = Client.configure(name(i))
    settings = [Wire.string("en_us"), <<10::signed-8, 0, 1, 0x7F, 1, 0, 1, 0>>]
    client = Client.send_packet(client, :configuration, "client_information", settings)
    client = Client.send_packet(client, :configuration, "finish_configuration", <<>>)
    {_, client} = Client.await(client, :play, "login")
    client = Client.send_packet(client, :play, "player_loaded", <<>>)
    client = read(client, System.monotonic_time(:millisecond) + 60_000, 0)
    send(parent, :viewed)

    receive do
      :walk -> :ok
    end

    :ok = :inet.setopts(client.socket, buffer: 1_048_576)
    {:ok, _} = :timer.send_interval(50, :step)
    walk(client, pose, i * 0.7, 0)
  end

  # Until its whole view is there.
  defp read(client, _until, 441), do: client

  defp read(client, until, chunks) do
    if System.monotonic_time(:millisecond) > until, do: raise("#{chunks} chunks only")
    {id, payload, client} = Client.read(client)
    name = Data.name(:play, :clientbound, id)
    if name == "disconnect", do: raise("disconnected: #{inspect(payload)}")
    chunks = if name == "level_chunk_with_light", do: chunks + 1, else: chunks
    read(Client.auto_reply(client, :play, name, payload), until, chunks)
  end

  defp walk(client, pose, angle, n) do
    receive do
      :step ->
        now = angle + n * @turn
        x = pose.x + (:math.cos(now) - :math.cos(angle)) * @radius
        z = pose.z + (:math.sin(now) - :math.sin(angle)) * @radius
        yaw = :math.fmod(now * 180 / :math.pi(), 360.0)
        move = <<x::float-64, pose.y::float-64, z::float-64, yaw::float-32, 0.0::float-32, 1>>
        punch = if rem(n, 20) == 10, do: [{"punch", <<>>}], else: []

        Client.send_raw(
          client,
          for(
            {name, payload} <-
              [{"move_player_pos_rot", move}] ++ punch ++ [{"client_tick_end", <<>>}],
            do: Wire.frame(Data.id(:play, :serverbound, name), payload, client.threshold)
          )
        )

        drain(client.socket)
        walk(client, pose, angle, n + 1)
    end
  end

  # What came since the last step, at once: the clients share the machine with
  # the server, and one that woke for each packet would slow it.
  defp drain(socket) do
    case :gen_tcp.recv(socket, 0, 0) do
      {:ok, _} -> drain(socket)
      {:error, :timeout} -> :ok
      {:error, reason} -> raise("disconnected while walking: #{inspect(reason)}")
    end
  end

  @doc "Raises unless the group's players walk: one that is stuck costs next to nothing."
  def walking!(group) do
    stuck =
      for {uuid, %{session: session}} <- :sys.get_state(group, 60_000).players,
          session.teleport_pending or session.player.living.health.value < 20.0,
          do: uuid

    if stuck != [], do: raise("#{length(stuck)} players do not walk")
  end

  @doc "How often and how much the server wrote to its connections so far."
  def written(clients) do
    for port <- Port.list(),
        {:connected, owner} <- [Port.info(port, :connected)],
        not MapSet.member?(clients, owner),
        {:ok, [send_cnt: count, send_oct: bytes]} <- [stat(port)],
        reduce: {0, 0} do
      {counts, all} -> {counts + count, all + bytes}
    end
  end

  defp stat(port) do
    with {:name, ~c"tcp_inet"} <- Port.info(port, :name),
         do: :inet.getstat(port, [:send_cnt, :send_oct])
  end

  def work(pid), do: Map.fetch!(ProfileWork.snapshot(), pid)

  @doc "What the group worked on between two of its records, in ms for each `kind` of callback."
  def spent(before, now) do
    for {kind, %{ns: ns, calls: calls}} <- now.callbacks do
      was = Map.get(before.callbacks, kind, %{ns: 0, calls: 0})
      {(ns - was.ns) / 1.0e6, calls - was.calls, kind}
    end
  end
end

argument = fn i, default -> String.to_integer(Enum.at(System.argv(), i, default)) end
players = argument.(0, "200")
seconds = argument.(1, "10")
world = Path.join(System.tmp_dir!(), "crowd-#{System.pid()}")
System.at_exit(fn _ -> File.rm_rf!(world) end)
Bench.Crowd.boot(world)
parent = self()

clients =
  for i <- 0..(players - 1) do
    {uuid, pose} = Bench.Crowd.seed(world, i, players)
    {uuid, spawn_link(fn -> Bench.Crowd.join(parent, i, pose) end)}
  end

for _ <- clients do
  receive do
    :viewed -> :ok
  end
end

for {_, pid} <- clients, do: send(pid, :walk)
Process.sleep(5_000)
hosts = clients |> Enum.map(&Valimc.Player.Storage.host(elem(&1, 0))) |> Enum.uniq()
[group] = hosts
Bench.Crowd.walking!(group)
IO.puts("#{players} players walk, process #{System.pid()}")
before = Bench.Crowd.work(group)

used = fn ->
  {said, 0} = System.cmd("python3", [Path.join(__DIR__, "rusage.py"), System.pid()])
  said |> String.split() |> Enum.map(&String.to_integer/1)
end

used_before = used.()
own = MapSet.new(clients, &elem(&1, 1))
{writes_before, bytes_before} = Bench.Crowd.written(own)
{_, _} = :erlang.statistics(:runtime)
{_, _} = :erlang.statistics(:wall_clock)

mark = fn -> {elem(Process.info(group, :reductions), 1), Bench.Crowd.work(group)} end

# The second that cost least of those that kept all their ticks: what else runs
# on the machine only ever adds to one.
best = fn marks ->
  for [{reductions, was}, {later, now}] <- Enum.chunk_every(marks, 2, 1, :discard),
      now.completed_ticks - was.completed_ticks >= 20 do
    ms = Bench.Crowd.spent(was, now) |> Enum.map(&elem(&1, 0)) |> Enum.sum()
    {ms / 20, div(later - reductions, 20)}
  end
  |> Enum.min(fn -> {0.0, 0} end)
end

measure = fn ->
  marks =
    Enum.reduce(1..seconds, [mark.()], fn _, marks ->
      Process.sleep(1000)
      [mark.() | marks]
    end)

  {elem(hd(marks), 0) - elem(List.last(marks), 0), best.(Enum.reverse(marks))}
end

# `CALLS=connection` samples the connection of one player instead of the group.
sampled =
  if System.get_env("CALLS") == "connection",
    do: hd(Valimc.Player.PlayerList.connections()),
    else: group

by = if System.get_env("BY") == "reductions", do: :reductions, else: :status

{{reductions, {best_ms, best_reductions}}, samples} =
  if System.get_env("CALLS"),
    do: Bench.StackSampler.during(sampled, by, measure),
    else: {measure.(), []}

{_, cpu} = :erlang.statistics(:runtime)
{_, wall} = :erlang.statistics(:wall_clock)
used = Enum.zip_with(used.(), used_before, &-/2)
{writes, bytes} = Bench.Crowd.written(own)
now = Bench.Crowd.work(group)
[message_queue_len: waiting, memory: memory] = Process.info(group, [:message_queue_len, :memory])
Bench.Crowd.walking!(group)
spent = Bench.Crowd.spent(before, now)
due = seconds * 20
ms = (spent |> Enum.map(&elem(&1, 0)) |> Enum.sum()) / due
ticks = now.completed_ticks - before.completed_ticks

:io.format(
  "~p players: worked ~.2f ms a tick, ~p reductions; ~p of ~p ticks, ~p messages wait, ~p MiB; ~.2f cores in all; best second ~.2f ms, ~p reductions~n",
  [
    players,
    ms,
    div(reductions, due),
    ticks,
    due,
    waiting,
    div(memory, 1_048_576),
    cpu / wall,
    best_ms,
    best_reductions
  ]
)

:io.format("~.1f writes of ~p bytes a second to each connection~n", [
  (writes - writes_before) / players / seconds,
  div(bytes - bytes_before, max(writes - writes_before, 1))
])

# The clients' too.
with [instructions, cycles] <- used,
     do:
       IO.puts(
         "#{div(instructions, due)} M instructions and #{div(cycles, due)} M cycles a tick in all"
       )

for {total, calls, kind} <- Enum.sort(spent, :desc), total / due >= 0.02 do
  :io.format("~8.3f ms ~8.1f  ~p~n", [total / due, calls / due, kind])
end

if path = System.get_env("SAMPLES"), do: File.write!(path, :erlang.term_to_binary(samples))

if samples != [] do
  rows = String.to_integer(System.get_env("ROWS", "120"))
  {unit, one} = if by == :status, do: {"ms", 1.0e6}, else: {"reductions", 1}
  Bench.StackSampler.print(samples, Bench.StackSampler.weight(samples) / due / one, unit, rows)
end

if System.get_env("MEMORY") do
  mib = &(&1 / 1_048_576)

  IO.puts(
    for {kind, bytes} <- :erlang.memory(), do: :io_lib.format("~s ~.1f  ", [kind, mib.(bytes)])
  )

  kinds =
    for pid <- Process.list(),
        info = Process.info(pid, [:memory, :binary, :dictionary, :garbage_collection_info]),
        info != nil do
      {module, _, _} = :proc_lib.translate_initial_call(pid)
      module = if MapSet.member?(own, pid), do: :a_client, else: module

      off_heap =
        info[:binary] |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()

      {module, info[:memory], off_heap}
    end
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn {module, rows} ->
      {rows |> Enum.map(&elem(&1, 1)) |> Enum.sum(), rows |> Enum.map(&elem(&1, 2)) |> Enum.sum(),
       length(rows), module}
    end)

  for {heap, binaries, count, module} <- kinds |> Enum.sort(:desc) |> Enum.take(12),
      do:
        :io.format("~8.1f MiB ~8.1f in binaries ~6w  ~p~n", [
          mib.(heap),
          mib.(binaries),
          count,
          module
        ])

  # What a connection really holds, and in what.
  connection = hd(Valimc.Player.PlayerList.connections())

  sizes = fn ->
    Process.info(connection, [:memory, :total_heap_size, :heap_size, :garbage_collection])
  end

  IO.inspect(sizes.(), label: "a connection")
  :erlang.garbage_collect(connection)
  IO.inspect(sizes.(), label: "collected")

  for {key, value} <- :sys.get_state(connection),
      size = :erts_debug.flat_size(value),
      size > 500,
      do: :io.format("~8w words  ~p~n", [size, key])

  tables = for t <- :ets.all(), do: {:ets.info(t, :memory) * 8, :ets.info(t, :name)}

  for {bytes, name} <- tables |> Enum.sort(:desc) |> Enum.take(12),
      do: :io.format("~8.1f MiB  ~p~n", [mib.(bytes), name])
end

File.rm_rf(world)
System.halt(0)
