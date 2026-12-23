# What maps cost their shard (VMC-051d): held maps drawn over a vanilla world
# while their players walk, and a wall of framed maps that players look at.
#
#   MIX_ENV=bench mix run --no-start bench/maps.exs OUT.json [TICKS]
#
# The held cases tick a shard by hand, so a tick's microseconds are its own:
# one map at the smallest and the largest scale, twenty maps of twenty players,
# and one map all twenty hold. The wall runs in the live shards: how long a
# thousand maps take to show themselves to twenty players, and what the shards
# do in the seconds after, in reductions.
Code.require_file("test/support/client.ex")

defmodule Bench.Maps do
  alias Valimc.World.{GameTick, Maps, View}
  alias Valimc.World.Maps.{MapData, MapShard}

  @world "minecraft:overworld"
  @shards System.schedulers_online()

  def run(out, ticks) do
    base = Path.join(System.tmp_dir!(), "valimc-maps-#{System.os_time()}")

    for {key, value} <- [
          world_path: base,
          port: 0,
          console: false,
          generator: :vanilla,
          seed: 20_261_020
        ],
        do: Application.put_env(:valimc, key, value)

    {:ok, _} = Application.ensure_all_started(:valimc)
    :ok = Valimc.TestScope.start()
    generate()

    held =
      for {name, players, maps, scale} <- [
            {"one map, scale 0", 1, 1, 0},
            {"one map, scale 4", 1, 1, 4},
            {"twenty maps", 20, 20, 0},
            {"one map, twenty hands", 20, 1, 0}
          ] do
        times = held(players, maps, scale, ticks)
        %{case: name, median_us: at(times, 0.5), p99_us: at(times, 0.99)}
      end

    report = %{ticks: ticks, held: held, wall: wall(1000, 20)}
    File.write!(out, JSON.encode!(report))
    IO.inspect(report)
    Application.stop(:valimc)
    File.rm_rf!(base)
  end

  # Four sections of eight chunks around the origin, and those beside them.
  defp generate do
    for rx <- -2..1, rz <- -2..1 do
      {:ok, owner} = Valimc.TestWorld.owner({rx, rz})
      :ok = Valimc.TestScope.simulate(owner, {rx, rz})
    end

    chunks = for cx <- -10..9, cz <- -10..9, do: {cx, cz}

    Valimc.TestWait.until(
      fn ->
        rows = View.load_chunks(View.new(:overworld), chunks).chunks
        Enum.all?(rows, fn {_, row} -> row != :unavailable end)
      end,
      120_000
    )
  end

  # A shard of the bench's own, whose maps no live shard has.
  defp held(players, maps, scale, ticks) do
    {:ok, state} = MapShard.init(index: @shards, dir: nil)
    sink = sink()
    uuids = for i <- 1..players, do: <<i::128>>
    ids = for i <- 1..maps, do: 1_000_000 + i

    state =
      Enum.reduce(ids, state, fn id, state ->
        data = MapData.fresh(@world, 0, 0, scale)
        {:noreply, state} = MapShard.handle_cast({:new, id, data}, state)
        state
      end)

    pairs = for {uuid, i} <- Enum.with_index(uuids), do: {Enum.at(ids, rem(i, maps)), uuid, i}
    for {id, uuid, i} <- pairs, do: walk(id, uuid, i, 0, sink)

    state =
      Enum.reduce(pairs, state, fn {id, uuid, _}, state ->
        {:noreply, state} = MapShard.handle_cast({:join, id, uuid}, state)
        state
      end)

    {times, _} =
      Enum.map_reduce(1..ticks, state, fn tick, state ->
        for {id, uuid, i} <- pairs, do: walk(id, uuid, i, tick, sink)
        {us, {:noreply, state}} = :timer.tc(fn -> MapShard.handle_info(:tick, state) end)
        flush()
        {us, state}
      end)

    for {id, uuid, _} <- pairs, do: Maps.leave(id, uuid)
    Process.exit(sink, :kill)
    times
  end

  # A sprinting player's step a tick, along the map and back.
  defp walk(id, uuid, i, tick, sink) do
    x = abs(rem(tick, 400) - 200) * 0.28 - 28

    row = %{
      name: "Player#{i}",
      dimension: @world,
      at: {x, i * 2.0 - 20},
      yaw: 90.0,
      frames: [],
      hidden: false,
      count: 1,
      held: 1,
      marks: [],
      connection: sink,
      threshold: 256
    }

    Maps.carry(id, uuid, row, false)
  end

  defp wall(maps, players) do
    ids =
      for i <- 1..maps do
        id =
          Maps.create(%{
            MapData.fresh(@world, 0, 0, 0)
            | colours: :crypto.strong_rand_bytes(16_384)
          })

        Maps.framed(id, {i, 70, 0}, 0, i)
        id
      end

    :ok = Maps.flush()
    framed = Map.new(Enum.with_index(ids, 1), fn {id, i} -> {i, {id, []}} end)
    parent = self()
    before = reductions()

    for i <- 1..players do
      spawn_link(fn ->
        state = %{player: %{uuid: <<i::128>>}, threshold: 256}
        Maps.watch(Maps.unwatched(), framed, state)
        count(maps, parent)
        Process.sleep(:infinity)
      end)
    end

    {us, _} =
      :timer.tc(fn -> for _ <- 1..players, do: receive(do: (:seen -> :ok)) end)

    Process.sleep(1000)
    shown = reductions()
    first = GameTick.current()
    Process.sleep(5000)

    %{
      maps: maps,
      players: players,
      shown_ms: div(us, 1000),
      reductions_to_show: shown - before,
      reductions_in_5_s_after: reductions() - shown,
      game_ticks_after: GameTick.current() - first
    }
  end

  # The colours of `left` maps are to come, a frame each.
  defp count(left, parent) when left <= 0, do: send(parent, :seen)

  defp count(left, parent) do
    receive do
      {:player_out, out} ->
        count(left - Enum.sum(for {:frames, frames} <- out, do: length(frames)), parent)
    end
  end

  defp reductions do
    Enum.sum(
      for index <- 0..(@shards - 1),
          do: Maps.shard(index) |> Process.whereis() |> Process.info(:reductions) |> elem(1)
    )
  end

  defp sink, do: spawn(fn -> sink_loop() end)
  defp sink_loop, do: receive(do: (_ -> sink_loop()))

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  defp at(times, part) do
    times = Enum.sort(times)
    Enum.at(times, min(floor(length(times) * part), length(times) - 1))
  end
end

[out | rest] = System.argv()
Bench.Maps.run(out, String.to_integer(Enum.at(rest, 0, "1000")))
