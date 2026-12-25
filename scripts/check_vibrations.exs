# Differential check of what listens (VMC-051e: `Valimc.World.GameEvents`, `Vibrations`,
# `Listening` and `Section.Sculk` with the block rules) against VibrationOracle's scenes, in a
# live world: a server starts, a survival player joins, and each scene is built in turn across
# the corner of four sections and stepped tick by tick. Before each tick its actions happen as a
# player's do between two ticks. Per tick must be vanilla's: the cells whose state changed, the
# sounds, level events and vibration particles sent, the game events the blocks raised, the
# darkness given, the avoided vibrations and the player's warnings.
Code.require_file("test/support/client.ex")

defmodule Check.Vibrations do
  import Bitwise
  alias Valimc.Data.{Blocks, Grid}
  alias Valimc.Player.{Advancements, Host, PlayerList, Storage, Warnings}
  alias Valimc.Protocol.{Data, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.World.{BlockBatch, GameEvents, GameRules, Region, Section}

  @events Valimc.Data.GameEvents.names()
  @ids Map.new(Enum.with_index(@events))
  @sound Data.id(:play, :clientbound, "sound")
  @particles Data.id(:play, :clientbound, "level_particles")
  @vibration Valimc.Protocol.Particles.id("minecraft:vibration")
  @sounds JSON.decode!(File.read!("priv/registry/combat_facts.json"))["sounds"]
  @resonate @sounds["minecraft:block.amethyst_block.resonate"]
  @replies for {"minecraft:entity.warden." <> _, id} <- @sounds, into: MapSet.new(), do: id
  @origin {128, 0}

  def join(parent) do
    {uuid, client} = Client.configure("Hearer")
    settings = [Wire.string("en_us"), <<4::signed-8, 0, 1, 0x7F, 1, 0, 1, 0>>]
    client = Client.send_packet(client, :configuration, "client_information", settings)
    client = Client.send_packet(client, :configuration, "finish_configuration", <<>>)
    {_, client} = Client.await(client, :play, "login")
    client = accept(client)
    client = Client.send_packet(client, :play, "player_loaded", <<>>)
    find = fn -> Enum.find_value(PlayerList.all(), &(&1.name == "Hearer" && &1.pid)) end
    connection = Valimc.TestWait.until(find)
    still = fn -> not Valimc.TestConn.state(connection).teleport_pending end
    Valimc.TestWait.until(still)
    at = %{x: 128.5, y: 107.0, z: 0.5, yaw: 0.0, pitch: 0.0}
    :ok = Valimc.TestConn.teleport(connection, at)
    client = accept(client)
    Valimc.TestWait.until(still)
    send(parent, {:joined, uuid})
    read(client)
  end

  defp accept(client) do
    {at, client} = Client.await(client, :play, "player_position")
    Client.auto_reply(client, :play, "player_position", at)
  end

  defp read(client) do
    {id, payload, client} = Client.read(client)
    read(Client.auto_reply(client, :play, Data.name(:play, :clientbound, id), payload))
  end

  @doc "The group that has the scenes' four sections and hosts the player."
  def group(uuid) do
    {x, z} = @origin

    keys =
      for dx <- [-1, 0], dz <- [-1, 0], do: Grid.region_key(Grid.chunk_key(x + dx, z + dz))

    Valimc.TestWait.until(
      fn ->
        try do
          with pid when is_pid(pid) <- Storage.host(uuid),
               state = :sys.get_state(pid),
               true <- Enum.all?(keys, &is_map_key(state.sections, &1)),
               %{session: %{life_stage: :alive}} <- state.players[uuid] do
            {pid, state.sections[hd(keys)].resource.epoch}
          else
            _ -> nil
          end
        catch
          # The group went into another as it was asked.
          :exit, _ -> nil
        end
      end,
      60_000
    )
  end

  # A scene plays in the group's process, as all that changes it does, so a
  # tick is a call of the group's own and not a wait for one.
  defp within({pid, _}, change), do: :sys.replace_state(pid, change, :infinity)

  defp called(state, message) do
    {:reply, {:ok, _}, state} = Region.handle_call(message, {self(), make_ref()}, state)
    state
  end

  defp step(state, ticks), do: called(state, {:step, ticks})

  defp set(state, cells) do
    for({at, _} = cell <- cells, do: {key(at), cell})
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(state, fn {key, cells}, state ->
      for part <- Enum.chunk_every(cells, 100), reduce: state do
        state ->
          %{epoch: epoch, revision: revision} = state.sections[key].resource
          {:ok, batch} = BlockBatch.prepare(Map.new(part))
          called(state, {:set_blocks, epoch, revision, batch})
      end
    end)
  end

  defp get(state, cells),
    do: Map.new(cells, &{&1, Section.read_block(state.sections[key(&1)].resource, &1)})

  defp key({x, _, z}), do: Grid.region_key(Grid.chunk_key(x, z))

  # The player as `change` leaves it, in health and in survival.
  defp player(state, uuid, change) do
    update_in(state.players[uuid].session, fn session ->
      living = session.player.living
      health = %{living.health | value: 20.0}
      mode = %{session.player.game_mode | current: :survival}
      player = change.(%{session.player | living: %{living | health: health}, game_mode: mode})
      %{session | player: player}
    end)
  end

  defp source(_uuid, 0), do: nil

  defp source(uuid, kind) when kind in 1..3 do
    %{
      uuid: uuid,
      kind: "minecraft:player",
      id: 1,
      player: uuid,
      spectator: kind == 3,
      careful: kind == 2,
      dampens: false
    }
  end

  defp source(_uuid, kind) do
    %{
      uuid: <<2::128>>,
      kind: "minecraft:item",
      id: 2,
      player: nil,
      spectator: false,
      careful: false,
      dampens: kind == 4
    }
  end

  defp act(state, uuid, ["emit", event, x, y, z, kind, block]) do
    block = if block >= 0, do: block
    GameEvents.emit(Enum.at(@events, event), {x, y, z}, source(uuid, kind), block)
    state
  end

  defp act(state, uuid, ["step", x, y, z, _]) do
    GameEvents.step_on({x, y, z}, fn -> source(uuid, 1) end, {x + 0.5, y + 0.5, z + 0.5})
    state
  end

  # What the group's process says and raises, told to this one between the
  # marks of its ticks.
  def trace({pid, _}) do
    any = [{:_, [], []}]

    for {mfa, spec} <- [
          {{__MODULE__, :mark, 1}, any},
          {{GameEvents, :emit_at, 4}, any},
          {{Advancements, :trigger, 2}, any},
          {{Host, :info, 3}, [{[:_, :_, {:splash, :_, :_}], [], []}]},
          {{Valimc.World, :publish, 2}, any}
        ],
        {:module, _} = Code.ensure_loaded(elem(mfa, 0)),
        do: 1 = :erlang.trace_pattern(mfa, spec, [:local])

    :erlang.trace(pid, true, [:call])
  end

  def mark(_tick), do: :ok

  defp traced({pid, _}) do
    ref = :erlang.trace_delivered(pid)
    collect(pid, ref, nil, %{})
  end

  defp collect(pid, ref, tick, told) do
    receive do
      {:trace, ^pid, :call, {__MODULE__, :mark, [tick]}} ->
        collect(pid, ref, tick, told)

      {:trace, ^pid, :call, {_, function, arguments}} ->
        events = event(function, arguments)
        collect(pid, ref, tick, Map.update(told, tick, events, &(events ++ &1)))

      {:trace_delivered, ^pid, ^ref} ->
        Map.new(told, fn {tick, events} -> {tick, Enum.sort(events)} end)
    end
  end

  defp event(:emit_at, [name, {x, y, z}, _, _]), do: [[x, y, z, -9, Map.fetch!(@ids, name)]]
  defp event(:trigger, [_, :avoid_vibration]), do: [[0, 0, 0, -10, 0]]

  defp event(:info, [state, uuid, {:splash, [{:afflict, _, {ticks, _, _, _, _}, _}], nil}]) do
    %{x: x, y: y, z: z} = state.players[uuid].session.player
    [[floor(x), floor(y), floor(z), -8, ticks]]
  end

  defp event(:publish, [_, {:level_events, events}]),
    do: for({{x, y, z}, type, data} <- events, do: [x, y, z, type, data])

  defp event(:publish, [_, event]) when elem(event, 0) == :sound,
    do: event |> elem(3) |> packet()

  defp event(_, _), do: []

  defp packet({@sound, payload}) do
    {id, rest} = payload |> IO.iodata_to_binary() |> Wire.take_varint()
    {_, rest} = Wire.take_varint(rest)

    <<x::signed-32, y::signed-32, z::signed-32, _::float-32, pitch::unsigned-32, _::binary>> =
      rest

    # Where a warden answers from the level random says.
    cond do
      (id - 1) in @replies -> [[0, 0, 0, -6, id - 1, 0]]
      id - 1 == @resonate -> [[x >>> 3, y >>> 3, z >>> 3, -6, id - 1, pitch]]
      true -> [[x >>> 3, y >>> 3, z >>> 3, -6, id - 1, 0]]
    end
  end

  defp packet({@particles, payload}) do
    case payload |> IO.iodata_to_binary() |> Wire.take_varint() do
      {@vibration, <<0, _::64, rest::binary>>} ->
        {ticks, <<_::16, x::float-64, y::float-64, z::float-64, _::binary>>} =
          Wire.take_varint(rest)

        [[floor(x), floor(y), floor(z), -7, ticks]]

      _ ->
        []
    end
  end

  defp packet(_), do: []

  @doc "Replay `scene`: `:ok` or the first tick that differs."
  def replay(scene, ticks, owner, uuid) do
    GameRules.set(:spawn_wardens, scene["wardens"])
    cells = Map.new(scene["cells"], fn [x, y, z, state] -> {{x, y, z}, state} end)
    steps = Map.new(scene["steps"], &{&1["t"], &1})

    touched =
      for step <- scene["steps"],
          [x, y, z | _] <-
            step["writes"] ++ for(["set" | cell] <- step["actions"], do: cell),
          uniq: true,
          do: {x, y, z}

    parent = self()

    within(owner, fn state ->
      state = build(state, scene, cells, uuid)

      {state, played} =
        Enum.reduce(0..(ticks - 1), {state, []}, fn t, {state, played} ->
          mark(t)
          state = tick(state, uuid, get_in(steps, [t, "actions"]) || [])
          level = Warnings.of(state.players[uuid].session.player).level
          {state, [{t, get(state, touched), level} | played]}
        end)

      mark(nil)
      send(parent, {:played, Enum.reverse(played)})
      state |> clear() |> step(50) |> clear() |> step(1)
    end)

    told = traced(owner)

    played =
      receive do
        {:played, played} -> played
      end

    known = Map.new(touched, &{&1, Map.get(cells, &1, 0)})

    Enum.reduce_while(played, {known, 0}, fn {t, ours, level}, {known, warnings} ->
      step = Map.get(steps, t, %{"writes" => [], "events" => []})
      warned = step["warnings"] || warnings
      theirs = for [x, y, z, s] <- step["writes"], into: known, do: {{x, y, z}, s}
      events = Map.get(told, t, [])
      # Before the first tick nothing listens, and nothing is raised.
      want = Enum.sort(for [_, _, _, kind | _] = e <- step["events"], t > 0 or kind != -9, do: e)

      cond do
        ours != theirs ->
          cells = for {at, s} <- ours, theirs[at] != s, do: {at, name(theirs[at]), name(s)}
          {:halt, {:differs, t, {:cells, cells}, want -- events, events -- want}}

        events != want ->
          {:halt, {:differs, t, :events, want -- events, events -- want}}

        level != warned ->
          {:halt, {:differs, t, :warnings, warned, level}}

        true ->
          {:cont, {theirs, warned}}
      end
    end)
    |> case do
      {:differs, _, _, _, _} = differs -> differs
      _ -> :ok
    end
  end

  defp name(state), do: {Blocks.name(Blocks.block_id(state)), Map.new(Blocks.properties(state))}

  defp build(state, %{"player" => [x, y, z]}, cells, uuid) do
    state
    |> set(cells)
    |> player(uuid, fn player ->
      player
      |> Map.merge(%{x: x, y: y, z: z, living: %{player.living | effects: %{}}})
      |> Warnings.put(Warnings.none())
    end)
    |> step(1)
  end

  # The actions, the group's tick and the player's own, which follows it.
  defp tick(state, uuid, actions) do
    state =
      for ["set", x, y, z, s] <- actions, reduce: state, do: (acc -> set(acc, [{{x, y, z}, s}]))

    state = actions |> Enum.reject(&(hd(&1) == "set")) |> Enum.reduce(state, &act(&2, uuid, &1))
    state = state |> step(1) |> player(uuid, & &1)
    # Its clock would call it early.
    now = System.monotonic_time(:millisecond)
    clock = %{state.players[uuid].session.simulation_clock | deadline: now}
    state = put_in(state.players[uuid].session.simulation_clock, clock)
    Host.info(state, uuid, {:player_tick, clock.token})
  end

  # The scene goes with the water it let out, and all it still had to do.
  defp clear(state) do
    box = for x <- 112..143, y <- 101..108, z <- -16..15, do: {x, y, z}

    case for {at, block} <- get(state, box), block != 0, do: {at, 0} do
      [] -> state
      left -> state |> set(left) |> clear()
    end
  end
end

[filename] = System.argv()
facts = JSON.decode!(File.read!(filename))
base = Path.join(System.tmp_dir!(), "valimc-vibrations-#{System.pid()}")
System.at_exit(fn _ -> File.rm_rf(base) end)

for {key, value} <- [
      world_path: base,
      port: 0,
      generator: :flat,
      region_ticks: :manual,
      player_ticks: :manual,
      random_tick_speed: 0,
      console: false
    ],
    do: Application.put_env(:valimc, key, value)

# The world starts with the tags of `with_tag_pack.exs`, if that runs this.
if packs = Application.get_env(:valimc, :tag_pack) do
  File.mkdir_p!(base)
  File.cp_r!(packs, Path.join(base, "datapacks"))
end

{:ok, _} = Application.ensure_all_started(:valimc)
Logger.configure(level: :error)

for rule <- [:spawn_mobs, :advance_time, :advance_weather, :block_drops],
    do: Valimc.World.GameRules.set(rule, false)

parent = self()
spawn_link(fn -> Check.Vibrations.join(parent) end)

uuid =
  receive do
    {:joined, uuid} -> uuid
  after
    60_000 -> raise "the player did not join"
  end

owner = Check.Vibrations.group(uuid)
Check.Vibrations.trace(owner)

results =
  for {scene, index} <- Enum.with_index(facts["scenes"]),
      do: {index, Check.Vibrations.replay(scene, facts["ticks"], owner, uuid)}

wrong = for {index, {:differs, _, _, _, _} = result} <- results, do: {index, result}
File.rm_rf(base)

if wrong != [] do
  [{index, {:differs, t, what, vanilla, ours}} | rest] = wrong

  IO.puts("""
  #{length(wrong)} of #{length(results)} scenes differ; first: scene #{index}, tick #{t}
    #{inspect(what, limit: 60)}
    vanilla: #{inspect(vanilla, limit: 80)}
    ours:    #{inspect(ours, limit: 80)}\
  """)

  for {index, {:differs, t, what, vanilla, ours}} <- Enum.take(rest, 12),
      do:
        IO.puts("  also scene #{index}, tick #{t}: #{inspect({what, vanilla, ours}, limit: 40)}")

  System.halt(1)
end

events = for scene <- facts["scenes"], step <- scene["steps"], _ <- step["events"], do: 1

IO.puts(
  "PASS: #{length(results)} vanilla scenes of #{facts["ticks"]} ticks (#{length(events)} events) " <>
    "are heard, shown and answered in a live group as in vanilla."
)
