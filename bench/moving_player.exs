# The cost of a player that walks with one other three blocks away (VMC-042d):
# each move packet with the server tick after it, in the walker's own session.
#
#   MIX_ENV=bench mix run --no-start bench/moving_player.exs <scratch-dir>
#
# Prints the microseconds and reductions of one move with its tick, over
# samples of 800 moves back and forth on flat ground, and what the other heard.
Code.require_file("test/support/client.ex")

defmodule Bench.MovingPlayer do
  alias Valimc.Player.{GameMode, Movement, PlayerList}
  alias Valimc.Player.State, as: PlayerState
  alias Valimc.Protocol.Data
  alias Valimc.TestClient, as: Client

  @moves 800
  @walk 0.2158

  def seed(base, name, pose) do
    mode = %{
      game_mode: GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival)
    }

    uuid = Valimc.Data.UUID.offline(name)
    inventory = %Valimc.Menus.Inventory{}
    {:ok, bytes} = PlayerState.encode(uuid, PlayerState.capture(Map.merge(pose, mode), inventory))
    path = Valimc.Player.Storage.path(base, uuid)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
  end

  def login(name) do
    {_, client} = Client.login(name)
    client = client |> Client.load_world() |> Client.send_packet(:play, "player_loaded", <<>>)
    pid = Enum.find(PlayerList.all(), &(&1.name == name)).pid
    Valimc.TestWait.until(fn -> Valimc.TestConn.state(pid).player.motion.settled end)
    {client, pid}
  end

  # Walks out and back in the session, and leaves it as it was.
  def sample(pid) do
    parent = self()

    Valimc.TestConn.replace(pid, fn state ->
      %{x: x, y: y, z: z} = state.player
      :erlang.garbage_collect()
      {:reductions, before} = Process.info(self(), :reductions)
      started = System.monotonic_time(:nanosecond)

      Enum.reduce(1..@moves, state, fn n, state ->
        way = rem(n, 40)
        at = %{x: x + @walk * min(way, 40 - way), y: y, z: z}
        state = Movement.move(%{state | motion_window: nil, simulation_due: false}, at, 1)
        Movement.sample_pose(%{state | simulation_due: true})
      end)

      took = System.monotonic_time(:nanosecond) - started
      {:reductions, now} = Process.info(self(), :reductions)
      send(parent, {:sample, took / @moves / 1000, (now - before) / @moves})
      PlayerList.update(state.connection, state.player)
      state
    end)

    receive do
      {:sample, us, reductions} -> {us, reductions}
    end
  end

  def heard(client, count \\ nil) do
    client =
      if count, do: client, else: Client.send_packet(client, :play, "ping_request", <<7::64>>)

    {id, body, client} = Client.read(client)

    case Data.name(:play, :clientbound, id) do
      "pong_response" -> {count || 0, client}
      "sound" -> heard(client, (count || 0) + 1)
      name -> heard(Client.auto_reply(client, :play, name, body), count || 0)
    end
  end
end

[base] = System.argv()
base = Path.expand(base)
false = File.exists?(base)
File.mkdir_p!(base)
Application.put_env(:valimc, :world_path, base)
Application.put_env(:valimc, :port, 0)
{:ok, _} = Application.ensure_all_started(:valimc)

pose = %{x: 8.5, y: 64.0, z: 8.5, yaw: 0.0, pitch: 0.0}
Bench.MovingPlayer.seed(base, "Walker", pose)
Bench.MovingPlayer.seed(base, "Watcher", %{pose | z: 11.5})
{_walker, pid} = Bench.MovingPlayer.login("Walker")
{watcher, _} = Bench.MovingPlayer.login("Watcher")

{samples, {sounds, _}} =
  Enum.map_reduce(1..30, {0, watcher}, fn _, {sounds, watcher} ->
    sample = Bench.MovingPlayer.sample(pid)
    {heard, watcher} = Bench.MovingPlayer.heard(watcher)
    {sample, {sounds + heard, watcher}}
  end)

samples = Enum.drop(samples, 5)

{times, reductions} =
  {Enum.sort(Enum.map(samples, &elem(&1, 0))), Enum.sort(Enum.map(samples, &elem(&1, 1)))}

IO.puts(
  "move and tick: median #{Float.round(Enum.at(times, 12), 2)} us, best #{Float.round(hd(times), 2)} us, " <>
    "#{round(Enum.at(reductions, 12))} reductions; #{sounds} sounds heard over #{30 * 800} moves"
)
