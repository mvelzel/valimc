# VMC-078: a short complete owner tick with natural spawning and real
# loopback survival sessions. This is a tick-budget gate, not a capacity or
# cross-server comparison. Terrain is the same synthetic plains surface and
# three cave layers in both runs; only player count/positions change.
# MIX_ENV=bench mix run --no-start bench/survival_group.exs BASE OUTPUT 1|8 [TICKS]
#
# VMC-044e7: `raid` in place of the player count runs the M4 gate's raid
# (VMC-084 item 4) instead: a village built at the origin of the same
# terrain, one survival player with Resistance V at its centre, hard and a
# Raid Omen of level 5 (eight waves, ravager riders included). Each wave
# fights 1200 ticks before the harness kills what is left of it; the run
# measures every tick from the omen to the raid's end.
# MIX_ENV=bench mix run --no-start bench/survival_group.exs BASE OUTPUT raid
Code.require_file("test/support/client.ex")

defmodule Bench.SurvivalGroup do
  alias Valimc.Data.{Blocks, Grid}
  alias Valimc.Player.{PlayerList, Storage}
  alias Valimc.Protocol.{Data, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.World.{Region, RegionStorage}

  def terrain(base) do
    caves = Enum.concat([-40..-37, -10..-7, 20..23])

    layers =
      for y <- -64..319, into: <<>> do
        name =
          cond do
            y == -64 -> "bedrock"
            y in caves -> "air"
            y < 60 -> "stone"
            y < 63 -> "dirt"
            y == 63 -> "grass_block"
            true -> "air"
          end

        <<Blocks.default_state(name)::16>>
      end

    biome = Data.registry_id("minecraft:worldgen/biome", "minecraft:plains")
    {:ok, image} = Valimc.Native.column_layers_image(layers, biome)

    for x <- -2..2, z <- -2..2 do
      key = {x, z}
      images = Map.new(Valimc.World.RegionGeneration.chunks_of(key), &{&1, image})
      :ok = RegionStorage.import(base, :overworld, key, %{columns: images})
    end
  end

  def positions(:raid), do: [{0, 0}]
  def positions(1), do: [{0, 0}]
  def positions(8), do: for(x <- [-96, 0, 96], z <- [-96, 0, 96], {x, z} != {0, 0}, do: {x, z})

  # Glass keeps stationary survival clients safe; entities beyond the native
  # 24-block exclusion radius still spawn, path, travel and interact normally.
  def shelter({x, z}) do
    glass = Blocks.default_state("glass")

    writes =
      for dx <- -2..2,
          dz <- -2..2,
          y <- 64..67,
          abs(dx) == 2 or abs(dz) == 2 or y == 67,
          into: %{},
          do: {{x + dx, y, z + dz}, glass}

    for {key, cells} <-
          Enum.group_by(writes, fn {{x, _, z}, _} -> Grid.region_key(Grid.chunk_key(x, z)) end) do
      {:ok, owner} = Valimc.World.owner({:overworld, elem(key, 0), elem(key, 1)})
      {:ok, observed} = Region.observe_blocks(owner, Enum.map(cells, &elem(&1, 0)))
      {:ok, _} = Region.set_blocks(owner, observed.fence, Map.new(cells))
    end
  end

  def client(parent, index, {x, z}) do
    name = "Budget#{index}"
    {uuid, client} = Client.configure(name)
    settings = [Wire.string("en_us"), <<10::signed-8, 0, 1, 0x7F, 1, 0, 1, 0>>]
    client = Client.send_packet(client, :configuration, "client_information", settings)
    client = Client.send_packet(client, :configuration, "finish_configuration", <<>>)
    {_, client} = Client.await(client, :play, "login")
    {at, client} = Client.await(client, :play, "player_position")
    client = Client.auto_reply(client, :play, "player_position", at)
    client = Client.load_world(client)
    client = Client.send_packet(client, :play, "player_loaded", <<>>)

    connection =
      Valimc.TestWait.until(fn ->
        Enum.find_value(PlayerList.all(), &(&1.name == name && &1.pid))
      end)

    Valimc.TestWait.until(fn -> not Valimc.TestConn.state(connection).teleport_pending end)

    :ok =
      Valimc.TestConn.teleport(connection, %{
        x: x + 0.5,
        y: 64.0,
        z: z + 0.5,
        yaw: 0.0,
        pitch: 0.0
      })

    {at, client} = Client.await(client, :play, "player_position")
    client = Client.auto_reply(client, :play, "player_position", at)
    Valimc.TestWait.until(fn -> not Valimc.TestConn.state(connection).teleport_pending end)
    send(parent, {:ready, index, uuid, connection, client.socket})
    read(parent, index, client)
  end

  defp read(parent, index, client) do
    {id, payload, client} = Client.read(client)
    name = Data.name(:play, :clientbound, id)
    if name == "disconnect", do: send(parent, {:disconnected, index, Base.encode64(payload)})
    read(parent, index, Client.auto_reply(client, :play, name, payload))
  rescue
    error in MatchError ->
      if error.term == {:error, :closed} do
        receive do
          :stop -> :ok
        after
          0 -> send(parent, {:disconnected, index, "socket closed"})
        end
      else
        reraise error, __STACKTRACE__
      end
  end

  def group(clients) do
    Valimc.TestWait.until(
      fn ->
        owners = clients |> Enum.map(&Storage.host(&1.uuid)) |> Enum.uniq()

        case owners do
          [pid] when is_pid(pid) ->
            state = :sys.get_state(pid)

            if map_size(state.players) == length(clients) and
                 Enum.all?(state.players, fn {_, p} ->
                   p.session.life_stage == :alive and
                     p.session.player.game_mode.current == :survival
                 end),
               do:
                 {pid,
                  state.sections
                  |> Map.values()
                  |> hd()
                  |> Map.fetch!(:resource)
                  |> Map.fetch!(:epoch)}

          _ ->
            nil
        end
      end,
      60_000
    )
  end

  def step(owner, ticks) do
    initial = System.monotonic_time(:millisecond)

    for n <- 1..ticks do
      receive do
        {:disconnected, index, reason} -> raise("client #{index} disconnected: #{reason}")
      after
        0 -> :ok
      end

      {us, {:ok, _}} = :timer.tc(fn -> Region.step(owner, 1) end)
      wait = initial + n * 50 - System.monotonic_time(:millisecond)
      if wait > 0, do: Process.sleep(wait)
      us
    end
  end

  def population({pid, _}) do
    state = :sys.get_state(pid)

    mobs =
      for {_, section} <- state.sections,
          {_, %{kind: :mob, body: body}} <- section.resource.entities.store.entries,
          do: body.type

    %{
      sections: map_size(state.sections),
      mobs: length(mobs),
      types: Enum.frequencies(mobs),
      players: map_size(state.players),
      queue: elem(Process.info(pid, :message_queue_len), 1)
    }
  end

  def profile(owner, :start) do
    modules = [
      Valimc.World.Region,
      Valimc.World.RegionData,
      Valimc.World.BlockRules,
      Valimc.World.Blocks,
      Valimc.Entity.Store,
      Valimc.Entity.Body,
      Valimc.Entity.MobTicks,
      Valimc.Entity.NativeMobs,
      Valimc.Native,
      Valimc.Player.Host,
      Valimc.World.Spawning
    ]

    for module <- modules, do: :erlang.trace_pattern({module, :_, :_}, true, [:call_time])
    :erlang.trace(elem(owner, 0), true, [:call])
    modules
  end

  def profile(owner, modules) do
    :erlang.trace(elem(owner, 0), false, [:call])

    rows =
      for module <- modules,
          {name, arity} <- module.module_info(:functions),
          {:call_time, entries} <- [:erlang.trace_info({module, name, arity}, :call_time)],
          is_list(entries),
          {pid, calls, seconds, us} <- entries,
          pid == elem(owner, 0),
          do: %{
            function: "#{inspect(module)}.#{name}/#{arity}",
            calls: calls,
            us: seconds * 1_000_000 + us
          }

    for module <- modules, do: :erlang.trace_pattern({module, :_, :_}, false, [:call_time])
    Enum.sort_by(rows, &(-&1.us))
  end

  def owner_info({pid, _}) do
    Process.info(pid, [
      :memory,
      :total_heap_size,
      :reductions,
      :garbage_collection,
      :message_queue_len
    ])
    |> Map.new()
    |> Map.update!(:garbage_collection, &Map.new/1)
  end

  def stats(samples) do
    sorted = Enum.sort(samples)
    n = length(sorted)
    at = fn q -> Enum.at(sorted, min(n - 1, floor(n * q))) / 1000 end

    %{
      p50_ms: at.(0.5),
      p95_ms: at.(0.95),
      p99_ms: at.(0.99),
      max_ms: List.last(sorted) / 1000,
      over_budget: Enum.count(samples, &(&1 > 50_000)),
      ticks: n
    }
  end
end

defmodule Bench.SurvivalGroup.Raid do
  @moduledoc false
  alias Valimc.Data.{Blocks, EffectTypes, Grid}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.World.Region

  # Eight houses round the origin, each a 5 × 5 plank box with a door
  # toward the centre, a bed inside and a job site by its door.
  @houses [{14, 14}, {-14, 14}, {14, -14}, {-14, -14}, {0, 22}, {0, -22}, {22, 0}, {-22, 0}]
  @jobs ~w(composter fletching_table cartography_table smithing_table stonecutter loom cauldron
           grindstone)
  @bell {3, 64, 3}
  @fight 1200
  @cap 16_000

  defp sign(n) when n > 0, do: 1
  defp sign(n) when n < 0, do: -1
  defp sign(_), do: 0

  # The door's wall faces the origin: its cell, its facing and the way out.
  defp door({cx, cz}) do
    if abs(cz) >= abs(cx) do
      s = sign(cz)
      {{cx, cz - 2 * s}, if(s > 0, do: "north", else: "south"), {0, -s}}
    else
      s = sign(cx)
      {{cx - 2 * s, cz}, if(s > 0, do: "west", else: "east"), {-s, 0}}
    end
  end

  def blocks do
    planks = Blocks.default_state("oak_planks")

    houses =
      for {{cx, cz} = house, job} <- Enum.zip(@houses, @jobs) do
        {{dx, dz}, facing, {ox, oz}} = door(house)

        walls =
          for x <- (cx - 2)..(cx + 2),
              z <- (cz - 2)..(cz + 2),
              y <- 64..67,
              y == 67 or abs(x - cx) == 2 or abs(z - cz) == 2,
              {x, z} != {dx, dz} or y > 65,
              into: %{},
              do: {{x, y, z}, planks}

        door =
          for {half, y} <- [{"lower", 64}, {"upper", 65}],
              into: %{},
              do: {{dx, y, dz}, Blocks.state("oak_door", %{"facing" => facing, "half" => half})}

        bed = %{
          {cx - 1, 64, cz} => Blocks.state("red_bed", %{"facing" => "east", "part" => "foot"}),
          {cx, 64, cz} => Blocks.state("red_bed", %{"facing" => "east", "part" => "head"})
        }

        # Beside the door, outside.
        site = %{{dx + ox + oz, 64, dz + oz + ox} => job_site(job)}
        walls |> Map.merge(door) |> Map.merge(bed) |> Map.merge(site)
      end

    bell = %{@bell => Blocks.state("bell", %{"attachment" => "floor", "facing" => "north"})}
    Enum.reduce(houses, bell, &Map.merge/2)
  end

  defp job_site("grindstone"), do: Blocks.state("grindstone", %{"face" => "floor"})
  defp job_site(name), do: Blocks.default_state(name)

  def build do
    for {key, cells} <-
          Enum.group_by(blocks(), fn {{x, _, z}, _} -> Grid.region_key(Grid.chunk_key(x, z)) end),
        # A block query takes at most 128 positions.
        batch <- Enum.chunk_every(Enum.sort(cells), 100) do
      {:ok, owner} = Valimc.World.owner({:overworld, elem(key, 0), elem(key, 1)})
      {:ok, observed} = Region.observe_blocks(owner, Enum.map(batch, &elem(&1, 0)))
      {:ok, _} = Region.set_blocks(owner, observed.fence, Map.new(batch))
    end

    :ok
  end

  # A villager outside each door and an iron golem by the bell.
  def villagers do
    mobs =
      for {house, n} <- Enum.with_index(@houses, 1) do
        {{dx, dz}, _, {ox, oz}} = door(house)
        {"minecraft:villager", <<0xB1, n::120>>, {dx + 2 * ox + 0.5, 64.0, dz + 2 * oz + 0.5}}
      end ++ [{"minecraft:iron_golem", <<0xB2, 1::120>>, {6.5, 64.0, -4.5}}]

    for {type, uuid, {x, _, z} = at} <- mobs do
      {:ok, body} = Body.new(type)
      key = Grid.region_key(Grid.chunk_key(floor(x), floor(z)))
      {:ok, owner} = Valimc.World.owner({:overworld, elem(key, 0), elem(key, 1)})
      :ok = Region.drop_items(owner, [Store.body_record(body, uuid, at)])
      uuid
    end
  end

  # Resistance V for the village's mobs: the village lives through every
  # wave, so the raid does.
  def protect(view, uuids) do
    resistance = EffectTypes.id("resistance")

    view.sections
    |> Enum.flat_map(fn owner ->
      case Region.effect_entities(
             owner,
             uuids,
             {:add, resistance, {1_000_000, 4, false, false, true}}
           ) do
        {:ok, changed} -> changed
        _ -> []
      end
    end)
    |> length()
  end

  @doc "The group's raids, occupied village POIs, mobs and section handles."
  def view({pid, _}) do
    state = :sys.get_state(pid, 30_000)

    mobs =
      for {_, section} <- state.sections,
          {_, %{kind: :mob, body: body}} <- section.resource.entities.store.entries,
          do: body.type

    %{
      raids: for({_, s} <- state.sections, {_, r} <- s.resource.raids, do: r),
      claims:
        state.sections |> Enum.map(fn {_, s} -> map_size(s.resource.poi_claims) end) |> Enum.sum(),
      mobs: length(mobs),
      types: Enum.frequencies(mobs),
      sections: for({_, s} <- state.sections, do: {pid, s.resource.epoch})
    }
  end

  # `/kill` of every raider the raid still counts, in whichever section
  # holds it.
  def kill(view, raid) do
    uuids = Enum.map(raid.members, &elem(&1, 0)) ++ raid.away

    Enum.reduce(view.sections, 0, fn owner, n ->
      Valimc.TestWait.until(fn ->
        case Region.kill_entities(owner, uuids) do
          {:ok, killed} -> n + killed
          _ -> false
        end
      end)
    end)
  end

  # The time the owner spent in its raid phase (`run_raids`) so far, in µs.
  def raid_time({pid, _}) do
    case :erlang.trace_info({Region, :run_raids, 2}, :call_time) do
      {:call_time, entries} when is_list(entries) ->
        Enum.find_value(entries, 0, fn {p, _, s, us} -> if p == pid, do: s * 1_000_000 + us end)

      _ ->
        0
    end
  end

  def trace({pid, _}) do
    :erlang.trace_pattern({Region, :run_raids, 2}, true, [:call_time])
    :erlang.trace(pid, true, [:call])
  end

  @doc """
  The raid from its omen to its end: ticks at the 50-ms cadence, the raid
  phase's time per tick, and the waves as the harness saw them (every 20
  ticks).
  """
  def run(owner, id) do
    initial = System.monotonic_time(:millisecond)
    acc = %{n: 0, ticks: [], raid: [], waves: [], groups: 0, wave_at: 0, killed: 0, last: nil}
    acc = loop(owner, id, initial, acc, raid_time(owner))

    %{
      acc
      | ticks: Enum.reverse(acc.ticks),
        raid: Enum.reverse(acc.raid),
        waves: Enum.reverse(acc.waves)
    }
  end

  defp loop(_owner, _id, _initial, %{n: n} = acc, _spent) when n >= @cap,
    do: Map.put(acc, :end, :cap)

  defp loop(owner, id, initial, acc, spent) do
    receive do
      {:disconnected, index, reason} -> raise("client #{index} disconnected: #{reason}")
    after
      0 -> :ok
    end

    n = acc.n + 1
    {us, {:ok, _}} = :timer.tc(fn -> Region.step(owner, 1) end)
    now = raid_time(owner)
    acc = %{acc | n: n, ticks: [us | acc.ticks], raid: [now - spent | acc.raid]}

    acc =
      if rem(n, 20) == 0 do
        view = view(owner)
        heap = elem(Process.info(elem(owner, 0), :total_heap_size), 1)
        acc = Map.update(acc, :heap_max, heap, &max(&1, heap))
        acc = Map.update(acc, :mobs_max, view.mobs, &max(&1, view.mobs))

        case Enum.find(view.raids, &(&1.id == id)) do
          nil ->
            Map.merge(acc, %{end: :stopped, done: true})

          raid ->
            acc = %{acc | last: Map.take(raid, [:status, :groups_spawned, :groups, :omen_level])}

            acc =
              if raid.groups_spawned > acc.groups do
                wave = %{
                  wave: raid.groups_spawned,
                  tick: n,
                  members: length(raid.members),
                  wave_members:
                    raid.members
                    |> Enum.filter(&(elem(&1, 1) == raid.groups_spawned))
                    |> length(),
                  mobs: view.mobs,
                  mob_types: view.types
                }

                %{acc | groups: raid.groups_spawned, wave_at: n, waves: [wave | acc.waves]}
              else
                acc
              end

            if raid.status == :ongoing and raid.members != [] and acc.groups > 0 and
                 n - acc.wave_at >= @fight and acc.killed < acc.groups do
              killed = kill(view, raid)
              [wave | rest] = acc.waves

              wave =
                Map.merge(wave, %{
                  killed: killed,
                  killed_at: n,
                  alive_at_kill: length(raid.members)
                })

              %{acc | killed: acc.groups, waves: [wave | rest]}
            else
              acc
            end
        end
      else
        acc
      end

    if Map.get(acc, :done) do
      acc
    else
      wait = initial + n * 50 - System.monotonic_time(:millisecond)
      if wait > 0, do: Process.sleep(wait)
      loop(owner, id, initial, acc, now)
    end
  end
end

[base, output, count | rest] = System.argv()
base = Path.expand(base)
count = if count == "raid", do: :raid, else: String.to_integer(count)
true = count in [1, 8, :raid]
ticks = String.to_integer(List.first(rest) || "200")
true = ticks in 20..1200
false = File.exists?(base)
File.mkdir_p!(base)

for {key, value} <- [
      world_path: base,
      port: 0,
      generator: :flat,
      seed: 42,
      default_game_mode: :survival,
      view_distance: 10,
      simulation_distance: 8,
      region_ticks: :manual,
      natural_spawning: true,
      console: false
    ],
    do: Application.put_env(:valimc, key, value)

{:ok, _} = Application.ensure_all_started(:valimc)
Bench.SurvivalGroup.terrain(base)
:ok = Valimc.World.Clock.configure({"minecraft:overworld", :paused, true})
:ok = Valimc.World.Clock.configure({"minecraft:overworld", :ticks, 18_000})
:ok = Valimc.World.Clock.flush()
parent = self()
raid? = count == :raid

village =
  if raid? do
    :ok = Valimc.World.Clock.configure({:difficulty, 3, true})
    :ok = Bench.SurvivalGroup.Raid.build()
    Bench.SurvivalGroup.Raid.villagers()
  end

clients =
  for {position, index} <- Enum.with_index(Bench.SurvivalGroup.positions(count), 1) do
    if not raid?, do: Bench.SurvivalGroup.shelter(position)

    {worker, monitor} =
      spawn_monitor(fn -> Bench.SurvivalGroup.client(parent, index, position) end)

    receive do
      {:ready, ^index, uuid, connection, socket} ->
        %{uuid: uuid, connection: connection, socket: socket, worker: worker, monitor: monitor}

      {:DOWN, ^monitor, _, _, reason} ->
        raise("client setup failed: #{inspect(reason)}")
    after
      60_000 -> raise("client setup timed out")
    end
  end

owner = Bench.SurvivalGroup.group(clients)
_ = Bench.SurvivalGroup.step(owner, 200)

# The raid: the village's POIs claimed, its mobs and the player kept alive,
# then a level-5 omen at the centre (what Raid Omen's last tick does).
raid =
  if raid? do
    alias Bench.SurvivalGroup.Raid

    Enum.reduce_while(1..120, nil, fn _, _ ->
      if Raid.view(owner).claims >= 12,
        do: {:halt, :ok},
        else: {:cont, Bench.SurvivalGroup.step(owner, 20)}
    end)

    view = Raid.view(owner)
    protected = Raid.protect(view, village)

    for c <- clients do
      for {effect, amplifier} <- [{"resistance", 4}, {"saturation", 0}] do
        {:ok, _} =
          Valimc.TestConn.add_effect(c.connection, Valimc.Data.EffectTypes.id(effect), [
            {1_000_000, amplifier, false, false, true}
          ])
      end
    end

    {:ok, record} = Valimc.World.Region.raid_omen(owner, {0, 64, 0}, 4)
    %{id: record.id, center: Tuple.to_list(record.center), claims: view.claims, protected: protected}
  end

before = Bench.SurvivalGroup.population(owner)
true = raid? or before.mobs > 0
profile = if System.get_env("PROFILE") == "calls", do: Bench.SurvivalGroup.profile(owner, :start)
if raid?, do: Bench.SurvivalGroup.Raid.trace(owner)
owner_before = Bench.SurvivalGroup.owner_info(owner)
metrics_before = Valimc.Data.Metrics.snapshot()
gcs_before = :erlang.statistics(:garbage_collection)
start = System.monotonic_time(:millisecond)

{samples, run} =
  if raid? do
    run = Bench.SurvivalGroup.Raid.run(owner, raid.id)
    {run.ticks, run}
  else
    {Bench.SurvivalGroup.step(owner, ticks), nil}
  end

elapsed = System.monotonic_time(:millisecond) - start
gcs_after = :erlang.statistics(:garbage_collection)
after_run = Bench.SurvivalGroup.population(owner)
owner_after = Bench.SurvivalGroup.owner_info(owner)

metrics =
  for {key, value} <- Valimc.Data.Metrics.snapshot(),
      delta = value - Map.get(metrics_before, key, 0),
      delta != 0,
      into: %{},
      do: {key, delta}

profile = if profile, do: Bench.SurvivalGroup.profile(owner, profile)

true = after_run.players == length(clients)
stats = Bench.SurvivalGroup.stats(samples)
{revision, 0} = System.cmd("git", ["rev-parse", "HEAD"])
{load, 0} = System.cmd("uptime", [])

raid_result =
  if raid? do
    waves =
      Enum.map(run.waves, fn wave ->
        # The wave's own ticks: from its spawn to the next wave's.
        next = Enum.find(run.waves, &(&1.wave == wave.wave + 1))
        span = Enum.slice(samples, (wave.tick - 1)..((next && next.tick - 2) || -1)//1)
        Map.put(wave, :ticks, Bench.SurvivalGroup.stats(span))
      end)

    raid
    |> Map.drop([:id])
    |> Map.merge(%{
      end: run[:end],
      last: run.last,
      waves: waves,
      raid_phase:
        Map.put(Bench.SurvivalGroup.stats(run.raid), :total_ms, Enum.sum(run.raid) / 1000),
      mobs_max: run[:mobs_max],
      heap_max_words: run[:heap_max],
      system_gcs: elem(gcs_after, 0) - elem(gcs_before, 0)
    })
  end

result = %{
  revision: String.trim(revision),
  mix_env: Mix.env(),
  elixir: System.version(),
  otp: :erlang.system_info(:otp_release) |> List.to_string(),
  schedulers: :erlang.system_info(:schedulers_online),
  load: String.trim(load),
  players: if(raid?, do: "raid", else: count),
  before: before,
  after: after_run,
  elapsed_ms: elapsed,
  stats: stats,
  raid: raid_result,
  raw_tick_us: samples,
  raw_raid_us: run && run.raid,
  harness_sha256: :crypto.hash(:sha256, File.read!(__ENV__.file)) |> Base.encode16(case: :lower),
  owner_before: owner_before,
  owner_after: owner_after,
  metrics: metrics,
  profile: profile,
  fixture:
    if(raid?,
      do:
        "seed42 plains surface, three cave layers; a village of eight houses (doors, beds, job sites), a bell, eight villagers and an iron golem with Resistance V at the origin; one survival session with Resistance V at the centre; hard, a level-5 raid; each wave killed 1200 ticks after it spawned; natural spawning, AI, physics, block rules and group durability active",
      else:
        "seed42 plains surface, three cave layers; real stationary survival sessions in glass shelters; natural spawning, AI, physics, block rules and group durability active"
    )
}

File.mkdir_p!(Path.dirname(output))
# The term first, so no result is lost to its encoding.
File.write!(output <> ".term", :erlang.term_to_binary(result))
File.write!(output, JSON.encode!(result))

IO.inspect(Map.drop(result, [:raw_tick_us, :raw_raid_us]),
  label: "survival group gate",
  limit: :infinity
)

for c <- clients do
  send(c.worker, :stop)
  :gen_tcp.close(c.socket)
end

:ok = Valimc.World.Region.flush(elem(owner, 0))
Application.stop(:valimc)
if stats.p99_ms > 50.0 or (not raid? and after_run.mobs == 0), do: System.halt(1)
