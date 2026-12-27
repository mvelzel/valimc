# What the locator bar costs a player's session and connection a tick with COUNT
# players in one dimension, all walking (VMC-097g). The session's part
# (`Valimc.Player.Waypoint.tick/1`) and the connection's
# (`Valimc.Session.LocatorBar.tick/3`) run by hand, no world around them.
#
#   mix run --no-start bench/locator_bar.exs OUT.json [COUNT] [TICKS]
#
# `near` has all in a square of 200 blocks, whose steps each client is told;
# `spread` over 4,000 blocks, most of them shown by their chunk or direction.
# Reported per player and tick: the median, mean, 90th and 99th percentile and
# most microseconds, and the packets.
alias Valimc.Menus.Inventory
alias Valimc.Player.{GameMode, PlayerList, Waypoint}
alias Valimc.Session.LocatorBar
alias Valimc.World.{GameRules, Scoreboard, Waypoints}

[out | rest] = System.argv()
[count, ticks] = Enum.map(rest ++ Enum.drop(["200", "200"], length(rest)), &String.to_integer/1)

Valimc.Entity.MobFacts.install!()
Waypoints.init!()
for table <- [PlayerList, Scoreboard], do: :ets.new(table, [:named_table, :public])
:persistent_term.put({GameRules, :locator_bar}, true)
:rand.seed(:exsss, {97, 7, 26})

walk = fn session ->
  %{x: x, z: z, yaw: yaw} = player = session.player
  yaw = yaw + (:rand.uniform() - 0.5) * 0.3
  # A sprint, 5.6 blocks a second.
  player = %{player | x: x + :math.cos(yaw) * 0.28, z: z + :math.sin(yaw) * 0.28, yaw: yaw}
  %{session | player: player}
end

# A player as in play, with a heap of its own: told `:walk` it steps and
# publishes, told `:look` it works its bar out; each answers its nanoseconds.
defmodule Bench.LocatorBar do
  def loop(session, bar, walk) do
    receive do
      {:walk, to} ->
        session = walk.(session)
        {spent, session} = :timer.tc(fn -> Waypoint.tick(session) end, :nanosecond)
        send(to, {self(), spent, 0})
        loop(session, bar, walk)

      {:look, to} ->
        player = Map.put(session.player, :receive_range, Waypoint.receive_range(session))
        center = {Bitwise.bsr(floor(player.x), 4), Bitwise.bsr(floor(player.z), 4)}

        {spent, {bar, told}} =
          :timer.tc(fn -> LocatorBar.tick(bar, player, {center, 10}, 256, 5) end, :nanosecond)

        told = for {:framed, _, count} <- told, do: count
        send(to, {self(), spent, Enum.sum(told)})
        loop(session, bar, walk)
    end
  end

  # One after another, so that they only share the table, not the processors.
  def each(pids, message) do
    for pid <- pids do
      send(pid, {message, self()})

      receive do
        {^pid, spent, told} -> {spent, told}
      end
    end
  end
end

run = fn size ->
  :ets.delete_all_objects(Waypoints)
  :ets.delete_all_objects(PlayerList)

  pids =
    for n <- 1..count do
      player = %{
        name: "p#{n}",
        uuid: <<n::128>>,
        x: :rand.uniform() * size,
        y: 64.0,
        z: :rand.uniform() * size,
        yaw: :rand.uniform() * 6.28,
        dimension: :overworld,
        living: %Valimc.Living{},
        game_mode: GameMode.new(:survival),
        pose: :standing,
        motion: %Valimc.Player.Motion{}
      }

      spawn_link(fn ->
        :ets.insert(PlayerList, {self(), player})

        session = %{
          connection: self(),
          phase: :configuration,
          inventory: Inventory.new(),
          waypoint: Waypoint.new(),
          player: player
        }

        Bench.LocatorBar.loop(session, %LocatorBar{}, walk)
      end)
    end

  # The first tick tracks everybody.
  [_ | rounds] =
    for _ <- 0..ticks do
      walked = Bench.LocatorBar.each(pids, :walk)
      looked = Bench.LocatorBar.each(pids, :look)
      for {{a, _}, {b, told}} <- Enum.zip(walked, looked), do: {a + b, told}
    end

  samples = rounds |> List.flatten() |> Enum.map(&elem(&1, 0))
  sent = rounds |> List.flatten() |> Enum.map(&elem(&1, 1)) |> Enum.sum()

  sorted = Enum.sort(samples)

  at = fn share ->
    Enum.at(sorted, min(floor(length(sorted) * share), length(sorted) - 1)) / 1000
  end

  %{
    median_us: at.(0.5),
    mean_us: Enum.sum(samples) / length(samples) / 1000,
    p90_us: at.(0.9),
    p99_us: at.(0.99),
    most_us: at.(1.0),
    packets: sent / length(sorted)
  }
end

result = %{players: count, ticks: ticks, near: run.(200), spread: run.(4_000)}
File.write!(out, Jason.encode!(result, pretty: true))
IO.puts(Jason.encode!(result, pretty: true))
