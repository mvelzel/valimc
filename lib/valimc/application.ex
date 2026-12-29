defmodule Valimc.Application do
  @moduledoc """
  The supervision tree (VMC-077a): five domain supervisors under a
  `rest_for_one` root, each with its own restart intensity, so a crash loop in
  one domain stops at that domain's supervisor and only a domain's restart
  restarts the domains after it.

  1. Infrastructure: the world settings, tick rate, clock, stopwatch and admin
     owners and the worker pools; independent of each other (`one_for_one`).
  2. Storage: the write-ahead log's stripes (`Valimc.Storage.Log`) and the
     per-session player stores.
  3. World: the region registries, the directory, the generation schedulers
     and the region owners; a directory restart restarts the schedulers and
     owners after it.
  4. Players: admission and its tables, login workers and connections.
  5. Network: the listener, the console and RCON (`one_for_one`; a listener
     restart touches no connection).

  The world's generation (`Valimc.World.Spec`) is read before any process
  starts; a world that does not read stops the start. Tables nobody owns as
  state (metrics counters, the generation pool's slots and waiters, the
  autosave flag) are created here, owned by the application for its whole
  life, instead of by a process that only holds them.
  """
  use Application

  @impl true
  def start(_type, _args) do
    Valimc.Admin.Properties.load!()
    raise_open_files_limit()
    open_world!()
    # Tables, facts and packets are made of the registries and tags of its packs.
    tags = Valimc.Commands.Datapacks.tags_at_start!(Valimc.config(:world_path))
    Valimc.Data.Tags.publish(Valimc.Data.Tags.prepare(tags))
    Valimc.Storage.SavedBiomes.open!(Valimc.config(:world_path))
    Valimc.Protocol.Data.load!()
    Valimc.World.Dimension.load!()
    Valimc.World.Chunk.load!()
    Valimc.Data.BlockFacts.install!()
    Valimc.World.Spawning.install!()
    Valimc.Entity.MobFacts.install!()
    # Generation threads first: a new world's spawn search generates.
    Valimc.Worldgen.Pool.init!()
    Valimc.Worldgen.Generator.init!()
    Valimc.Net.LoginFlow.init!()
    Valimc.Commands.init!()
    Valimc.Data.Metrics.init!()
    Valimc.Data.Latency.init!()
    Valimc.Player.Inputs.init!()
    Valimc.Data.LogLimit.init!()
    Valimc.Data.ProfileTicks.init!()
    Valimc.Entity.Ids.init!()
    Valimc.World.Saving.init!()
    Valimc.World.GameTick.init!()
    Valimc.World.Waypoints.init!()
    Valimc.Storage.Log.init!()
    Valimc.Net.Status.init!()
    Valimc.Net.Welcome.init!()
    Valimc.Session.Replication.scale_entities(Valimc.config(:entity_range_percentage))

    if not Valimc.Player.GameMode.valid?(Valimc.config(:default_game_mode)),
      do: raise("Invalid default game mode")

    schedulers = max(System.schedulers_online(), 1)
    # Chunk packet encodes start without a call (VMC-077w).
    Valimc.World.Jobs.init_slots!(:chunk_encode, schedulers)

    infrastructure = [
      Valimc.World.Settings,
      Valimc.World.TickRate,
      {Valimc.World.Clock, []},
      {Valimc.World.Stopwatches, []},
      # When a wandering trader is tried for (VMC-097d).
      Valimc.World.TraderTimer,
      {Valimc.Admin.Lists, []},
      Valimc.Admin.Profiler,
      {Task.Supervisor, name: Valimc.ItemWorkers, max_children: schedulers},
      {Task.Supervisor, name: Valimc.TransferWorkers, max_children: schedulers * 4},
      # The server's random sequences (VMC-044b1); writes run on TransferWorkers.
      Valimc.World.RandomSequences,
      # The world's scoreboard (VMC-052b); its file is written there too.
      Valimc.World.Scoreboard,
      # The storages of `/data` (VMC-053q1), likewise.
      Valimc.World.CommandStorage,
      # The boss bars of `/bossbar` (VMC-053q3), likewise.
      Valimc.World.BossBars,
      # The maps players and frames hold (VMC-051d), likewise.
      Valimc.World.Maps
    ]

    storage = [
      # The write-ahead log's stripes, per world folder (VMC-077f).
      {Registry, keys: :unique, name: Valimc.StorageRegistry},
      dynamic(Valimc.StorageSupervisor, 1024),
      # The processes holding a player's durable state (`Valimc.Player.Storage`).
      {Registry, keys: :duplicate, name: Valimc.PlayerRegistry},
      # Backups of the running world (VMC-055a), one at a time.
      {Task.Supervisor, name: Valimc.BackupWorkers, max_children: 4},
      Valimc.Storage.Backups
    ]

    # A directory restart fences every region owner and its writer (VMC-019b3a).
    world =
      [
        {Registry, keys: :unique, name: Valimc.RegionRegistry},
        # Region topic => subscribed connections (duplicate keys).
        {Registry, keys: :duplicate, name: Valimc.VisibilityRegistry},
        {Valimc.World.Directory, []},
        Valimc.World.LoadTurns,
        # One generation scheduler per generated dimension (VMC-077n), stopped
        # after the regions that persist its chunks.
        {Registry, keys: :unique, name: Valimc.Worldgen.Schedulers},
        dynamic(Valimc.Worldgen.SchedulerSupervisor, Valimc.config(:max_regions)),
        dynamic(Valimc.RegionSupervisor, Valimc.config(:max_regions)),
        # One regionizer per dimension decides which sections share a group
        # (VMC-077j2); one that restarts rebuilds from the routes.
        {Registry, keys: :unique, name: Valimc.Regionizers}
        | Enum.map(Valimc.World.Dimension.ids(), &{Valimc.World.Regionizer, &1})
      ]

    players = [
      Valimc.Player.PlayerList,
      Valimc.Player.Backlog,
      {Valimc.Net.Auth.DiscoverySupervisor, []},
      Valimc.Net.LoginJobs,
      Valimc.Net.Auth.Profiles,
      {Task.Supervisor,
       name: Valimc.ProfileWorkers, max_children: Valimc.config(:profile_workers)},
      # Connections not yet in play, by address (`Valimc.Net.Listener`).
      {Registry, keys: :duplicate, name: Valimc.PendingLogins},
      # Players' command jobs: at most one per connection (VMC-077a), and one
      # per group for its command blocks (VMC-053r2).
      {Task.Supervisor,
       name: Valimc.CommandWorkers,
       max_children: Valimc.config(:max_connections) + Valimc.config(:max_regions)},
      dynamic(Valimc.ConnectionSupervisor, Valimc.config(:max_connections)),
      # The world's data packs and what the server runs of them each tick
      # (VMC-053r1). Last, so that they take no connection with them.
      Valimc.Worldgen.OwnTemplates,
      Valimc.Commands.Datapacks,
      Valimc.Commands.GameLoop,
      # The run of the packs' tests (VMC-053r7).
      Valimc.Commands.TestRuns,
      # The groups' runners of command blocks (VMC-053r2).
      Valimc.Commands.BlockRuns.supervisor(),
      # What runs without a player waits for the packs: its furnaces cook by
      # their recipes (VMC-008a).
      {Valimc.World.ForcedChunks, []}
    ]

    # VMC-010f: the console reads standard input once the server listens.
    # VMC-010g: RCON, when enabled. VMC-010h: the query protocol, when enabled.
    network =
      [Valimc.Net.Listener, Valimc.Net.ProfileWeb] ++
        if(Valimc.config(:console), do: [Valimc.Net.Console], else: []) ++
        if(Valimc.config(:rcon), do: [Valimc.Net.Rcon], else: []) ++
        if(Valimc.config(:query), do: [Valimc.Net.Query], else: [])

    Supervisor.start_link(
      [
        domain(Valimc.Infrastructure, infrastructure, :one_for_one),
        domain(Valimc.Storage, storage, :rest_for_one),
        domain(Valimc.WorldSupervisor, world, :rest_for_one),
        domain(Valimc.PlayersSupervisor, players, :rest_for_one),
        domain(Valimc.Network, network, :one_for_one)
      ],
      strategy: :rest_for_one,
      max_restarts: 3,
      max_seconds: 30,
      name: Valimc.Supervisor
    )
  end

  # A domain absorbs bursts of its children's crashes (10 in 10 s) before it
  # gives up and the root restarts it and the domains after it.
  defp domain(name, children, strategy) do
    %{
      id: name,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [children, [strategy: strategy, max_restarts: 10, max_seconds: 10, name: name]]}
    }
  end

  # The world folder is this server's until its OS process ends (VMC-055a).
  defp open_world! do
    with path when is_binary(path) <- Valimc.config(:world_path) do
      case Valimc.Storage.WorldFolder.open(path) do
        {:ok, lock} -> :persistent_term.put({Valimc.Storage.WorldFolder, :lock}, lock)
        {:error, reason} -> raise "Cannot open the world at #{path}: #{closed(reason)}"
      end
    end
  end

  defp closed({:other_minecraft_version, version}),
    do:
      "it is of Minecraft #{version}, and this is #{Valimc.Data.Version.minecraft()}. " <>
        "Export it with the ValiMC of #{version} and import that (docs/hosting.md)."

  defp closed(reason), do: inspect(reason)

  # Vanilla's JVM raises the soft open-files limit toward the hard one; sockets
  # need it (the logs open O(stripes) files, VMC-077f).
  defp raise_open_files_limit do
    require Logger

    case Valimc.Native.set_open_files_limit(1_048_576) do
      {:ok, {soft, hard}} -> Logger.info("Open files: limit #{soft} (hard #{hard})")
      {:error, reason} -> Logger.warning("Open files limit unchanged: #{inspect(reason)}")
    end
  end

  defp dynamic(name, max_children),
    do: {DynamicSupervisor, strategy: :one_for_one, name: name, max_children: max_children}
end
