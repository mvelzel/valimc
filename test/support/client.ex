defmodule Valimc.TestClient do
  @doc "The connection process whose login name is `name` (connections may exit concurrently)."
  def connection(name) do
    Enum.find_value(DynamicSupervisor.which_children(Valimc.ConnectionSupervisor), fn {_, pid, _,
                                                                                       _} ->
      try do
        if :sys.get_state(pid).login_name == name, do: pid
      catch
        :exit, _ -> nil
      end
    end)
  end

  @moduledoc false
  alias Valimc.Protocol.{Data, Encryption, ItemStack, Wire}

  def connect do
    {:ok, socket} =
      :gen_tcp.connect(
        {127, 0, 0, 1},
        Valimc.Net.Listener.port(),
        [:binary, active: false, packet: :raw],
        30_000
      )

    %{socket: socket, buffer: <<>>, threshold: nil}
  end

  def close(client), do: :gen_tcp.close(client.socket)

  def await_position(pid, expected, _budget \\ nil) do
    Valimc.TestWait.until(fn ->
      player = :sys.get_state(pid, 30_000).player
      if Map.take(player, Map.keys(expected)) == expected, do: player
    end)
  end

  def teleport(client, pid, pose) do
    :ok = Valimc.TestConn.teleport(pid, pose)
    {body, client} = await(client, :play, "player_position")
    client = auto_reply(client, :play, "player_position", body)
    {id, _} = Wire.take_varint(body)
    await_confirmed(pid, id, System.monotonic_time(:millisecond) + 30_000)
    client
  end

  defp await_confirmed(pid, id, deadline) do
    cond do
      not :sys.get_state(pid, 30_000).teleport_pending ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise "teleport #{id} was not confirmed; the session is at " <>
                "#{Valimc.TestConn.state(pid).teleport}\n" <> Valimc.TestConn.streams()

      true ->
        Process.sleep(5)
        await_confirmed(pid, id, deadline)
    end
  end

  def send_packet(client, phase, name, payload),
    do:
      send_raw(client, Wire.frame(Data.id(phase, :serverbound, name), payload, client.threshold))

  def send_raw(client, bytes) do
    bytes = IO.iodata_to_binary(bytes)

    bytes =
      case Map.get(client, :cipher) do
        nil ->
          bytes

        cipher ->
          {:ok, encrypted} = Encryption.encrypt(cipher, bytes)
          encrypted
      end

    :ok = :gen_tcp.send(client.socket, bytes)
    client
  end

  def read(%{kept: [{id, body} | kept]} = client), do: {id, body, %{client | kept: kept}}

  def read(client) do
    case Wire.next_frame(client.buffer, 2_097_152, client.threshold) do
      {:ok, id, body, rest} ->
        {id, body, %{client | buffer: rest}}

      :more ->
        # Generous on a loaded host; a passing read returns as data arrives (VMC-073).
        {:ok, bytes} = :gen_tcp.recv(client.socket, 0, 30_000)

        bytes =
          case Map.get(client, :cipher) do
            nil ->
              bytes

            cipher ->
              {:ok, decrypted} = Encryption.decrypt(cipher, bytes)
              decrypted
          end

        read(%{client | buffer: client.buffer <> bytes})

      error ->
        raise "Invalid server frame: #{inspect(error)}"
    end
  end

  def await(client, phase, name, limit \\ 300) do
    if limit == 0, do: raise("Packet #{name} not received")
    {id, body, client} = read(client)
    packet = Data.name(phase, :clientbound, id)

    if packet == "disconnect" and name != "disconnect",
      do: raise("Disconnected while awaiting #{name}: #{inspect(body)}")

    if packet == name,
      do: {body, client},
      else: await(auto_reply(client, phase, packet, body), phase, name, limit - 1)
  end

  @doc "Read until each packet of `names` has come once, in whatever order: their bodies by name."
  def await_all(client, phase, names, bodies \\ %{}, limit \\ 300) do
    if limit == 0, do: raise("Packets #{inspect(names)} not received")
    {id, body, client} = read(client)
    name = Data.name(phase, :clientbound, id)
    client = auto_reply(client, phase, name, body)
    left = names -- [name]
    bodies = if name in names, do: Map.put(bodies, name, body), else: bodies
    if left == [], do: {bodies, client}, else: await_all(client, phase, left, bodies, limit - 1)
  end

  @doc "An explosion that pushes the player: the body of its packet, the push and the client."
  def await_blast(client, limit) do
    names = ["explode", "add_entity_motion"]
    {bodies, client} = await_all(client, :play, names, %{}, limit)
    {_id, impulse} = Wire.take_varint(bodies["add_entity_motion"])
    {:ok, impulse, <<>>} = Valimc.Protocol.PackedVelocity.take(impulse)
    {bodies["explode"], impulse, client}
  end

  @doc "Read until the entity `id` spawns."
  def await_spawn(client, id) do
    {body, client} = await(client, :play, "add_entity")
    if match?({^id, _}, Wire.take_varint(body)), do: client, else: await_spawn(client, id)
  end

  def auto_reply(client, :play, "player_position", body) do
    {id,
     <<x::float-64, y::float-64, z::float-64, _delta::binary-size(24), yaw::float-32,
       pitch::float-32, _flags::32>>} = Wire.take_varint(body)

    send_packet(client, :play, "accept_teleportation", [
      Wire.varint(id),
      <<x::float-64, y::float-64, z::float-64, yaw::float-32, pitch::float-32>>
    ])
  end

  # The fastest rate vanilla accepts keeps test streams short (VMC-070).
  def auto_reply(client, :play, "chunk_batch_finished", _),
    do: send_packet(client, :play, "chunk_batch_received", <<64.0::float-32>>)

  def auto_reply(client, :play, "keep_alive", body),
    do: send_packet(client, :play, "keep_alive", body)

  def auto_reply(client, :play, "container_set_content", body) do
    {container, body} = Wire.take_varint(body)
    {state_id, body} = Wire.take_varint(body)
    {count, body} = Wire.take_varint(body)
    {items, body} = take_items(body, count, [])
    {:ok, carried, <<>>} = ItemStack.take(body)

    Map.put(client, :inventory, %{
      container: container,
      state_id: state_id,
      items: items,
      carried: carried
    })
  end

  def auto_reply(client, :play, "set_experience", <<progress::float-32, rest::binary>>) do
    {level, rest} = Wire.take_varint(rest)
    {total, <<>>} = Wire.take_varint(rest)
    Map.put(client, :experience, %{level: level, progress: progress, total: total})
  end

  def auto_reply(client, :play, "set_held_slot", body) do
    {slot, <<>>} = Wire.take_varint(body)
    Map.put(client, :selected, slot)
  end

  def auto_reply(client, :play, "player_abilities", <<flags, fly::float-32, walk::float-32>>) do
    Map.put(client, :abilities, %{flags: flags, flying_speed: fly, walking_speed: walk})
  end

  def auto_reply(client, :play, "set_camera", body) do
    {id, <<>>} = Wire.take_varint(body)
    Map.put(client, :camera, id)
  end

  # Whoever looks through an entity that goes has to be told anew.
  def auto_reply(%{camera: camera} = client, :play, "remove_entities", body) do
    {count, body} = Wire.take_varint(body)
    {ids, _} = Enum.map_reduce(1..count//1, body, fn _, body -> Wire.take_varint(body) end)
    if camera in ids, do: Map.delete(client, :camera), else: client
  end

  def auto_reply(client, :play, "update_attributes", body) do
    {entity, body} = Wire.take_varint(body)
    {count, body} = Wire.take_varint(body)
    {values, <<>>} = take_attributes(body, count, %{})
    values = Map.new(values, fn {id, value} -> {{entity, id}, value} end)
    Map.put(client, :attributes, Map.merge(Map.get(client, :attributes, %{}), values))
  end

  def auto_reply(client, :play, "set_entity_data", body) do
    {id, rest} = Wire.take_varint(body)
    take_metadata(client, id, rest)
  end

  def auto_reply(client, :play, "set_equipment", body) do
    {id, rest} = Wire.take_varint(body)
    take_equipment(client, id, rest)
  end

  def auto_reply(client, _, _, _), do: client

  defp take_attributes(body, 0, values), do: {values, body}

  defp take_attributes(body, count, values) do
    {id, <<base::float-64, body::binary>>} = Wire.take_varint(body)
    {count_modifiers, body} = Wire.take_varint(body)

    {modifiers, body} =
      Enum.map_reduce(List.duplicate(nil, count_modifiers), body, fn _, body ->
        {name, <<amount::float-64, operation, body::binary>>} = Wire.take_string(body)
        {{name, amount, operation}, body}
      end)

    take_attributes(body, count - 1, Map.put(values, id, {base, modifiers}))
  end

  defp take_equipment(client, id, <<flags, rest::binary>>) do
    {:ok, stack, rest} = ItemStack.take(rest)
    slot = Bitwise.band(flags, 127)
    equipment = Map.get(client, :equipment, %{})
    slots = Map.put(Map.get(equipment, id, %{}), slot, stack)
    client = Map.put(client, :equipment, Map.put(equipment, id, slots))
    if flags >= 128, do: take_equipment(client, id, rest), else: client
  end

  defp take_metadata(client, id, <<0, 0, flags, rest::binary>>),
    do: put_metadata(client, id, :entity_flags, flags, rest)

  defp take_metadata(client, id, <<6, 20, pose, rest::binary>>),
    do: put_metadata(client, id, :entity_poses, pose, rest)

  defp take_metadata(client, id, <<8, 0, flags, rest::binary>>),
    do: put_metadata(client, id, :entity_use, flags, rest)

  defp take_metadata(client, id, <<index, 1, rest::binary>>) when index in [1, 7] do
    {value, rest} = Wire.take_varint(rest)
    put_metadata(client, id, if(index == 1, do: :entity_air, else: :entity_frozen), value, rest)
  end

  defp take_metadata(client, id, <<9, 3, health::float-32, rest::binary>>),
    do: put_metadata(client, id, :entity_health, health, rest)

  defp take_metadata(client, _id, _rest), do: client

  defp put_metadata(client, id, key, value, rest),
    do: take_metadata(Map.update(client, key, %{id => value}, &Map.put(&1, id, value)), id, rest)

  defp take_items(body, 0, items), do: {Enum.reverse(items), body}

  defp take_items(body, count, items) do
    {:ok, item, body} = ItemStack.take(body)
    take_items(body, count - 1, [item | items])
  end

  def begin_login(name) do
    client = connect()

    send_packet(client, :handshake, "intention", [
      Wire.varint(Valimc.protocol_version()),
      Wire.string("localhost"),
      <<25565::16, 2>>
    ])

    send_packet(client, :login, "hello", [Wire.string(name), <<0::128>>])
    client
  end

  @doc "Log in to a server that encrypts, up to the key packet: the client, its answer and its keys."
  def begin_key(name) do
    {body, client} = await(begin_login(name), :login, "key")
    {answer, keys} = answer_key(body, name)
    {client, answer, keys}
  end

  @doc "What the client answers a key packet, and its own side of the keys."
  def answer_key(<<salt::binary-8, body::binary>>, name) do
    {"server", body} = Wire.take_string(body, 20)
    {44, <<_x509::binary-12, server::binary-32, authenticate>>} = Wire.take_varint(body)
    {public, private} = :crypto.generate_key(:ecdh, :x25519)
    shared = :crypto.compute_key(:ecdh, server, private, :x25519)
    keys = Encryption.derive(shared, salt, authenticate == 1, name, {server, public})
    answer = IO.iodata_to_binary([44, Encryption.encoded(public), keys.signature])
    {answer, %{keys | incoming: keys.outgoing, outgoing: keys.incoming}}
  end

  @doc "Turn encryption on once the server says so."
  def encrypt(client, keys) do
    {<<1>>, client} = await(client, :login, "apply_options")
    client = send_packet(client, :login, "options_applied", <<>>)
    Map.put(client, :cipher, Encryption.new(keys))
  end

  def configure(name), do: configure_session(begin_login(name), name)

  def configure_session(client, name) do
    {body, client} = await(client, :login, "setup_compression")
    {threshold, <<>>} = Wire.take_varint(body)
    {body, client} = await(client, :login, "login_finished")
    <<uuid::binary-size(16), body::binary>> = body
    {^name, body} = Wire.take_string(body)
    {count, body} = Wire.take_varint(body)
    {properties, <<_session_id::binary-size(16), 2>>} = take_properties(body, count, [])
    client = Map.put(client, :properties, properties)
    client = send_packet(client, :login, "login_acknowledged", <<>>)
    client = %{client | threshold: threshold}
    {packs, client} = await(client, :configuration, "select_known_packs")
    client = send_packet(client, :configuration, "select_known_packs", packs)
    {_, client} = await(client, :configuration, "finish_configuration")
    {uuid, client}
  end

  defp take_properties(body, 0, values), do: {Enum.reverse(values), body}

  defp take_properties(body, count, values) when count in 1..16 do
    {name, body} = Wire.take_string(body)
    {value, <<signed, body::binary>>} = Wire.take_string(body)
    {signature, body} = if signed == 1, do: Wire.take_string(body), else: {nil, body}
    take_properties(body, count - 1, [%{name: name, value: value, signature: signature} | values])
  end

  def login(name), do: login_session(begin_login(name), name)

  def login_session(client, name) do
    {uuid, client} = configure_session(client, name)
    client = send_packet(client, :configuration, "finish_configuration", <<>>)
    {_, client} = await(client, :play, "login")
    {body, client} = await(client, :play, "player_position")

    {_,
     <<x::float-64, y::float-64, z::float-64, _delta::binary-size(24), yaw::float-32,
       pitch::float-32, _flags::32>>} = Wire.take_varint(body)

    client = Map.put(client, :pose, %{x: x, y: y, z: z, yaw: yaw, pitch: pitch})
    client = auto_reply(client, :play, "player_position", body)
    # The position packet precedes the player's listing in `PlayerList`; tests look the
    # player up right after login (VMC-073).
    Valimc.TestWait.until(fn -> Enum.any?(Valimc.Player.PlayerList.all(), &(&1.name == name)) end)
    {uuid, client}
  end

  # Every packet sent before `/stats` has been handled once its reply arrives. Other
  # system chat on the way (join and leave lines) is skipped (VMC-073).
  def barrier(client) do
    client = send_packet(client, :play, "chat_command", Wire.string("stats"))
    {_body, client} = await_stats(client)
    client
  end

  @doc "As `barrier/1`, by the ping request, which no spam limit counts."
  def sync(client) do
    client = send_packet(client, :play, "ping_request", <<7::64>>)
    {<<7::64>>, client} = await(client, :play, "pong_response", 5000)
    client
  end

  # The reply can trail a long burst (inventory and chunk packets), so the read
  # limit is generous.
  def await_stats(client) do
    {body, client} = await(client, :play, "system_chat", 5000)

    if :binary.match(body, " schedulers") != :nomatch,
      do: {body, client},
      else: await_stats(client)
  end

  # View distance 2, the vanilla minimum the test server allows: 7×7 chunks.
  # A stream that stalls for 45 seconds says what it waits for. On a busy host
  # others show before the last chunk: those packets are read after it, as
  # when the chunks come at once.
  @others ["add_entity", "set_entity_data"]
  def load_world(client, expected \\ 49, count \\ 0, deadline \\ nil, kept \\ [])

  def load_world(client, expected, expected, _deadline, kept),
    do: Map.put(client, :kept, Enum.reverse(kept))

  def load_world(client, expected, count, deadline, kept) do
    now = System.monotonic_time(:millisecond)
    deadline = deadline || now + 45_000

    if now > deadline,
      do: raise("#{count} of #{expected} chunks arrived\n" <> Valimc.TestConn.streams())

    {id, body, client} = read(client)
    name = Data.name(:play, :clientbound, id)
    client = auto_reply(client, :play, name, body)
    if name == "disconnect", do: raise("disconnected while the world loads: #{inspect(body)}")
    count = count + if(name == "level_chunk_with_light", do: 1, else: 0)
    kept = if name in @others and count > 0, do: [{id, body} | kept], else: kept
    load_world(client, expected, count, deadline, kept)
  end
end

defmodule Valimc.TestRegionGate do
  @moduledoc """
  Stall a region owner for tests (suspend it): its calls and commits wait,
  while its published snapshots stay readable as they are.
  """
  def stall(pid), do: :sys.suspend(pid)

  def resume(pid) do
    if Process.alive?(pid), do: :sys.resume(pid)
    :ok
  end
end

defmodule Valimc.TestDisk do
  @moduledoc """
  Durable region state for tests, in the owners' codec formats: what a region's
  checkpoint and log frames hold (`RegionStorage.records/3`), and fixtures
  written as its checkpoint while the region does not run.
  """
  alias Valimc.Storage.{Checkpoint, Log}
  alias Valimc.World.{Containers, RegionStorage}
  alias Valimc.Entity.Store

  @junk "corrupt"

  @doc """
  `:items` as `%{records, ledger}` (the entity records and the handoff
  ledger), `:containers` (nil while
  empty), `:blocks` the cells not folded into
  column images; `:corrupt` when the checkpoint is unreadable.
  """
  def read(base, key, part) do
    before = checkpointed(base, key)

    case RegionStorage.read(base, :overworld, key) do
      {:ok, parts} ->
        # A running owner may write a checkpoint and drop the log it covers while
        # this reads the one before.
        if checkpointed(base, key) == before,
          do: encode(part, key, parts),
          else: read(base, key, part)

      {:error, :invalid_checkpoint} ->
        :corrupt
    end
  end

  defp checkpointed(base, key) do
    case Checkpoint.read(path(base, key)) do
      {:ok, checkpoint} -> checkpoint && checkpoint.seq
      _ -> nil
    end
  end

  defp encode(:blocks, _key, parts), do: parts.cells

  defp encode(:items, _key, parts) do
    if parts.items == [] and parts.ledger == Store.empty_ledger(),
      do: nil,
      else: %{records: parts.items, ledger: parts.ledger}
  end

  defp encode(:containers, _key, parts),
    do: if(parts.containers != %Containers{}, do: parts.containers)

  @doc "Stops a section held outside a group; its checkpoint is on disk after it."
  def stop(state) do
    Valimc.World.RegionData.terminate(:shutdown, state)
    :ok = Valimc.World.RegionStorage.written(state.storage)
  end

  @doc """
  Replace `part` of a region that is not running: `:items` as `%{records}`
  (and optionally `ledger`), `:containers` (nil
  for none), `:blocks` cells to add.
  """
  def write(base, key, part, value) when part in [:blocks, :items, :containers] do
    {:ok, seq, records} = RegionStorage.records(base, :overworld, key)

    records =
      records
      |> Map.reject(fn {record, _} -> part != :blocks and owns?(part, record) end)
      |> Map.merge(records(part, key, value))

    :ok = Checkpoint.write(path(base, key), seq, records)
  end

  defp owns?(:items, {kind, _}) when kind in [:entity, :handoff, :handoff_in],
    do: true

  defp owns?(:containers, {kind, _}) when kind in [:container, :containers],
    do: true

  defp owns?(_, _), do: false

  defp records(_part, _key, nil), do: %{}

  defp records(:blocks, _key, cells),
    do: Map.new(cells, fn {pos, block} -> {{:cell, pos}, block} end)

  defp records(:items, key, data) do
    ledger = Map.get(data, :ledger, Store.empty_ledger())
    {:ok, items} = Store.restore(key, data.records, ledger)

    RegionStorage.part_records(:items, items)
  end

  defp records(:containers, _key, %Containers{} = containers),
    do: RegionStorage.part_records(:containers, containers)

  @doc "Make a stopped region's checkpoint unreadable; `repair/2` undoes it."
  def corrupt(base, key) do
    path = path(base, key)

    original =
      case File.read(path) do
        {:ok, bytes} -> bytes
        {:error, :enoent} -> ""
      end

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, original <> @junk)
  end

  def repair(base, key) do
    path = path(base, key)
    bytes = File.read!(path)

    case binary_part(bytes, 0, byte_size(bytes) - byte_size(@junk)) do
      "" -> File.rm!(path)
      original -> File.write!(path, original)
    end
  end

  defp path(base, key), do: Checkpoint.path(base, {:region, :overworld, key})

  @doc """
  The log stripe section `key` of the world at `base` commits to (started if
  needed): its group's (VMC-077j), once the regionizer has placed it.
  """
  def stripe(base, key) do
    route = route(key)
    :ok = Log.sync(base, route)
    [{pid, _}] = Registry.lookup(Valimc.StorageRegistry, {base, Log.stripe(route)})
    pid
  end

  defp route(key) do
    _ = Valimc.World.Regionizer.groups(:overworld)

    case Valimc.TestWorld.lookup(key) do
      {pid, _, _} -> :sys.get_state(pid, 30_000).route
      nil -> {:region, :overworld, key}
    end
  end

  @doc """
  Make the next append of region `key`'s stripe fail with an I/O error (its
  segment moved to a directory that does not exist, so it will not open): the
  owners whose frames it held stop, as for a failing disk; nothing reaches the
  log. The stripe appends again once the directory exists.
  """
  def break_log(base, key) do
    :sys.replace_state(stripe(base, key), fn %{log: log} = state ->
      %{state | log: %{log | segment: Path.join([log.dir, "missing", "log"])}}
    end)

    :ok
  end

  def await_exit(pid, timeout \\ 30_000) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      timeout -> raise "#{inspect(pid)} did not stop"
    end
  end
end

defmodule Valimc.TestConn do
  @moduledoc "A connection's state for assertions; its asynchronous jobs live in `Valimc.Player.Jobs`."

  # Generous on a loaded host; a free owner answers at once (VMC-073).
  # A connection answers with its session merged in, wherever the session runs
  # (VMC-077i3); any other process with its state.
  def state(pid, timeout \\ 30_000) do
    if connection?(pid),
      do: GenServer.call(pid, :debug_state, timeout),
      else: :sys.get_state(pid, timeout)
  end

  @doc "Replace the session wherever it runs; returns the new state, as `:sys.replace_state/2`."
  def replace(pid, fun) do
    if connection?(pid),
      do: GenServer.call(pid, {:debug_update, fun}, 30_000),
      else: :sys.replace_state(pid, fun)
  end

  defp connection?(pid) when is_pid(pid),
    do: match?({Valimc.Net.Connection, :init, _}, :proc_lib.initial_call(pid))

  defp connection?(_), do: false

  @doc "What every connection's chunk stream waits for, for a failure's message."
  def streams do
    for %{pid: pid, name: name} <- Valimc.Player.PlayerList.all(), into: "" do
      link = :sys.get_state(pid, 30_000)
      sender = Map.update!(link.chunk_sender, :ready, &Map.keys/1)

      sections =
        for {{x, z} = key, {chunks, cue, ready, unchecked}} <- link.pending.sections do
          section = {link.player.dimension, x, z}
          route = Valimc.World.Directory.lookup(section)
          source = Valimc.World.stream_source(section)
          told = with {pid, _, _} <- link.wanted[section], do: pid

          {key, MapSet.to_list(chunks), cue, MapSet.to_list(ready), unchecked, route, source,
           told}
        end

      inspect(
        %{
          name: name,
          teleports: {link.teleport_pending, state(pid).teleport_pending},
          inputs: {link.inputs, link.inputs_handled},
          view: link.view,
          sender: sender,
          pending: sections
        },
        limit: :infinity,
        pretty: true
      ) <> "\n"
    end
  end

  @doc "The connection's active job of `kind` (`:mining`, `:placement`, ...), or nil."
  def job(state, kind), do: Valimc.Player.Jobs.get(state.jobs, kind)

  @doc "Run `fun` on the session wherever it runs; `fun.(state)` answers as a call does."
  def call(pid, fun), do: GenServer.call(pid, {:debug_call, fun}, 30_000)

  # Server-authorized changes tests make to a playing session.

  @doc "Relocate the player to `destination` (x, y, z, yaw and pitch)."
  def teleport(pid, destination) do
    call(pid, fn
      %{phase: :play, life_stage: :alive} = state ->
        if is_map(destination) and map_size(destination) == 5 and
             Enum.all?([:x, :y, :z, :yaw, :pitch], &Map.has_key?(destination, &1)) and
             Valimc.Player.State.valid_pose?(destination) do
          next = Valimc.Player.Movement.relocate(state, Map.merge(state.player, destination))
          {:reply, :ok, next}
        else
          {:reply, {:error, :invalid_teleport}, state}
        end

      state ->
        {:reply, {:error, :not_playing}, state}
    end)
  end

  @doc "Set a bounded velocity without replacing the accepted position."
  def set_velocity(pid, velocity) do
    alias Valimc.Player.{Kinetics, Movement}

    call(pid, fn
      %{phase: :play, life_stage: :alive} = state ->
        if Kinetics.valid_velocity?(velocity) and Kinetics.admissible?(state.player, velocity) do
          velocity = velocity |> Tuple.to_list() |> Enum.map(&(&1 * 1.0)) |> List.to_tuple()
          motion = %{state.player.motion | velocity: velocity, settled: false}
          player = %{state.player | motion: motion}
          Valimc.Player.PlayerList.update(state.connection, player)
          state = %{state | player: player, pose_checked: nil, login_velocity_pending: false}
          state = Movement.send_velocity(state, velocity)
          {:reply, :ok, Movement.sample_pose(state)}
        else
          {:reply, {:error, :invalid_velocity}, state}
        end

      state ->
        {:reply, {:error, :not_playing}, state}
    end)
  end

  @doc "Apply fall damage through the player's hurt window."
  def fall_damage(pid, amount) do
    call(pid, fn
      %{phase: :play} = state ->
        case Valimc.Living.Health.hurt_window(state.player.living.health, amount) do
          {:ok, selected} ->
            try do
              {result, next} = Valimc.Player.Vitals.apply_damage(state, selected, :fall)
              {:reply, {:ok, result}, next}
            catch
              {:disconnect, _, current} -> {:stop, :normal, {:error, :disconnected}, current}
            end

          error ->
            {:reply, error, state}
        end

      state ->
        {:reply, {:error, :not_playing}, state}
    end)
  end

  @doc "Apply an effect."
  def add_effect(pid, id, incoming) do
    call(pid, fn
      %{phase: :play, life_stage: :alive} = state ->
        try do
          case Valimc.Player.Vitals.apply_effect(state, id, incoming) do
            {:ok, changed, next} -> {:reply, {:ok, changed}, next}
            {:error, _} = error -> {:reply, error, state}
          end
        catch
          {:disconnect, _, current} -> {:stop, :normal, {:error, :disconnected}, current}
        end

      state ->
        {:reply, {:error, :not_playing}, state}
    end)
  end
end

defmodule Valimc.TestRegion do
  @moduledoc "Region owner probes that do not depend on how durable writes are queued."

  @doc """
  The state of a section (VMC-077j): of an owner handle `{pid, epoch}`
  wherever the section moved since, or of group `pid`'s section `key` (its
  only or first section by default).
  """
  def section(owner, key \\ nil)

  def section({pid, epoch}, nil) when is_pid(pid) and is_reference(epoch) do
    # A group a merge emptied retires (VMC-077y), also while it is asked: the
    # section's route names its group.
    case group_state(pid) do
      %{epochs: %{^epoch => key}, sections: sections} -> sections[key].resource
      state -> section({moved_to!(state, epoch), epoch})
    end
  end

  def section(pid, key) when is_pid(pid) do
    sections = :sys.get_state(pid, 30_000).sections
    key = key || sections |> Map.keys() |> Enum.min()
    sections[key].resource
  end

  @doc "What `fun` answers in the group's process, where game events are raised and heard."
  def within({pid, _epoch}, fun) do
    {test, ref} = {self(), make_ref()}

    :sys.replace_state(pid, fn state ->
      send(test, {ref, fun.()})
      state
    end)

    receive do
      {^ref, result} -> result
    end
  end

  defp group_state(pid) do
    :sys.get_state(pid, 30_000)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] -> nil
  end

  # The group the section of `epoch` moved to, by its route.
  defp moved_to!(_state, epoch) do
    case Valimc.World.Directory.epoch_owner(epoch) do
      pid when is_pid(pid) -> pid
      nil -> raise "no section of epoch #{inspect(epoch)} is routed"
    end
  end

  @doc "Change a section's state: of an owner handle, or group `pid`'s (`key`, or its first)."
  def replace_section(owner, fun, key \\ nil)

  def replace_section({pid, epoch}, fun, nil) when is_pid(pid) and is_reference(epoch) do
    pid = if Process.alive?(pid), do: pid, else: moved_to!(nil, epoch)
    # In one step with the lookup, so a move cannot come between them.
    moved =
      :sys.replace_state(pid, fn s ->
        case s.epochs do
          %{^epoch => key} ->
            %{s | sections: Map.update!(s.sections, key, &%{&1 | resource: fun.(&1.resource)})}

          _ ->
            s
        end
      end)

    case moved.epochs do
      %{^epoch => _} -> :ok
      _ -> replace_section({moved_to!(moved, epoch), epoch}, fun)
    end
  end

  def replace_section(pid, fun, key) when is_pid(pid) do
    :sys.replace_state(pid, fn s ->
      key = key || s.sections |> Map.keys() |> Enum.min()
      %{s | sections: Map.update!(s.sections, key, &%{&1 | resource: fun.(&1.resource)})}
    end)

    :ok
  end

  @doc "Whether a durable mutation is being planned or a frame (or a reply on one) is in flight."
  def writing?(resource),
    do:
      Valimc.World.Jobs.running?(resource.jobs, :plan) or
        Valimc.World.RegionStorage.busy?(resource.storage)

  @doc "Whether a frame of the owner is on its way to the log."
  def in_flight?(resource), do: map_size(resource.storage.in_flight) > 0

  @doc """
  The expiry of a contact grant a test builds itself (container contexts, table
  grants): `ms` scaled like the owner's widest accepted window (VMC-073).
  """
  def grant_expires(ms \\ 250),
    do: System.monotonic_time(:millisecond) + ms * Valimc.config(:owner_call_scale)

  @doc """
  Wait until collision readers see `block` at `position`: the published snapshot
  follows durable writes once the owner is quiescent, which a loaded host can lag
  behind the edit (VMC-073).
  """
  def await_published({x, _, z} = position, block) do
    key = Valimc.Data.Grid.region_key(Valimc.Data.Grid.chunk_key(x, z))
    {:ok, owner} = Valimc.TestWorld.existing_owner(key)
    Valimc.TestWait.until(fn -> published_block(owner, position) == block end)
    :ok
  end

  @doc "`TestBlocks.set/2`, then `await_published/2`: the edit as collision readers will see it."
  def set_published(position, block) do
    with :ok <- Valimc.TestBlocks.set(position, block), do: await_published(position, block)
  end

  @doc """
  `set_published/2`, then wait until the session of `connection` has seen the edit, when
  it stands beside it: the edit drops geometry it sampled earlier, so a tick between the
  two would have no frame (VMC-073).
  """
  def set_published({x, _, z} = position, block, connection) do
    %{pose_generation: generation, player: player} = :sys.get_state(connection, 30_000)

    with :ok <- set_published(position, block) do
      if abs(x + 0.5 - player.x) <= 4 and abs(z + 0.5 - player.z) <= 4,
        do:
          Valimc.TestWait.until(fn ->
            :sys.get_state(connection, 30_000).pose_generation > generation
          end)

      :ok
    end
  end

  @doc "The block at `position` as collision readers see it (the published snapshot)."
  def published_block({_pid, _epoch}, position),
    do: Valimc.World.View.block(Valimc.World.View.new(), position)

  @doc "Expire every permit an owner holds, now (grant lifetimes without sleeping, VMC-073)."
  def expire_permits({pid, _epoch}), do: expire_permits(pid)

  def expire_permits(pid) do
    past = System.monotonic_time(:millisecond) - 1

    Valimc.TestRegion.replace_section(pid, fn resource ->
      entries =
        Map.new(resource.permits.entries, fn {token, e} -> {token, %{e | expires: past}} end)

      %{resource | permits: %{resource.permits | entries: entries}}
    end)
  end
end

defmodule Valimc.TestScope do
  @moduledoc """
  Per-owner config for concurrent tests: owners started for the given region keys or
  player UUIDs read `overrides` (e.g. `world_path: base, item_simulation: true`)
  instead of the global app env, until the test exits. See `Valimc.config/2`.
  """
  @table Valimc.ScopedConfig

  @doc "Create the override table, owned by a process that outlives every test."
  def start do
    {:ok, _} = Agent.start(fn -> :ets.new(@table, [:named_table, :public]) end)
    :ok
  end

  @doc "Apply `overrides` to the owners of `scopes` started during this test."
  def isolate(scopes, overrides) do
    rows = for scope <- List.wrap(scopes), {key, value} <- overrides, do: {{scope, key}, value}
    true = :ets.insert(@table, rows)
    ExUnit.Callbacks.on_exit(fn -> Enum.each(rows, &:ets.delete_object(@table, &1)) end)
    :ok
  end

  @doc """
  Cleanup for an owner or store: kill it rather than `terminate_child/2`, whose
  graceful shutdown would hold the shared supervisor (and every concurrent test's
  admissions) while a suspended writer stalls the owner's final flush.
  """
  def kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    end
  end

  @doc """
  Teardown before removing a test world: stop the region owners around
  `key`, gracefully so their final writes finish first. A player's view (distance
  2) loads the neighbouring regions, which would otherwise keep writing into the
  removed directory (VMC-073).
  """
  def stop_neighbourhood(key, opts \\ []) do
    # Serial socket tests also stop the regions around the world spawn, which a
    # respawn or a spawn-point join loads with the test's world path.
    regions = neighborhood(key, Keyword.get(opts, :radius, 1))
    regions = if opts[:spawn], do: regions ++ neighborhood({0, 0}), else: regions

    for region <- Enum.uniq(regions),
        {pid, _} <- Valimc.TestWorld.registered(region),
        do: DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)

    :ok
  end

  @doc "Wait for a stopped test world's detached unload checkpoints before removing its files."
  def await_checkpoints(base) do
    Valimc.TestWait.until(fn ->
      Registry.select(Valimc.StorageRegistry, [
        {{{:checkpoint, :"$1"}, :_, :_}, [], [:"$1"]}
      ])
      |> Enum.all?(&(not String.starts_with?(&1, base <> "/")))
    end)

    :ok
  end

  @doc """
  Teardown for serial suites whose every Nether and End owner is their own: stop
  the region owners and generation schedulers of other dimensions. Their chunks
  may still be generating (VMC-075), and a region can start a scheduler again,
  so this repeats until none is left.
  """
  def stop_dimensions do
    elsewhere = [{{{:"$1", :_, :_}, :"$2", :_}, [{:"=/=", :"$1", :overworld}], [:"$2"]}]
    schedulers = [{{{:_, :"$1"}, :"$2", :_}, [{:"=/=", :"$1", :overworld}], [:"$2"]}]

    running =
      for {registry, supervisor, pattern} <- [
            {Valimc.RegionRegistry, Valimc.RegionSupervisor, elsewhere},
            {Valimc.Worldgen.Schedulers, Valimc.Worldgen.SchedulerSupervisor, schedulers}
          ],
          pid <- Registry.select(registry, pattern),
          Process.alive?(pid),
          do: {supervisor, pid}

    if running == [] do
      :ok
    else
      for {supervisor, pid} <- running, do: DynamicSupervisor.terminate_child(supervisor, pid)
      stop_dimensions()
    end
  end

  @doc """
  Stop the connections whose players save under the world `base` and wait
  until their files hold their last frames, so no save races `File.rm_rf!`
  (VMC-073).
  """
  def stop_players(base) do
    players =
      for player <- Valimc.Player.PlayerList.all(),
          match?(%{storage: %{base: b}} when is_binary(b), state = safe_state(player.pid)),
          String.starts_with?(state.storage.base, base),
          do: player

    for player <- players,
        do: DynamicSupervisor.terminate_child(Valimc.ConnectionSupervisor, player.pid)

    for player <- players,
        do:
          Valimc.TestWait.until(fn ->
            Registry.lookup(Valimc.PlayerRegistry, player.uuid) == []
          end)

    :ok
  end

  defp safe_state(pid) do
    Valimc.TestConn.state(pid)
  catch
    :exit, _ -> nil
  end

  @doc "`key` and the region keys within `radius` of it (owners a handoff may start)."
  def neighborhood({rx, rz}, radius \\ 1),
    do: for(x <- (rx - radius)..(rx + radius), z <- (rz - radius)..(rz + radius), do: {x, z})

  @doc """
  The calling test holds a `:forced` ticket over every chunk of region `key`
  (owner `owner`), so its chunks tick when stepped (VMC-077e).
  """
  def simulate(owner, {rx, rz} = key) do
    size = Valimc.Data.Grid.region_size()
    chunks = for x <- 0..(size - 1), z <- 0..(size - 1), do: {rx * size + x, rz * size + z}
    Valimc.World.Region.ticket(owner, key, :forced, chunks)
  end
end

defmodule Valimc.TestWait do
  @moduledoc """
  Waiting on a loaded host (VMC-073): poll a condition until it holds or a generous
  wall-clock deadline passes, never a fixed count of short sleeps. A passing wait
  returns as soon as its condition does.
  """
  @deadline 30_000

  @doc "The condition's truthy value once it holds; fails the test at the deadline."
  def until(fun, timeout \\ @deadline) do
    poll(fun, System.monotonic_time(:millisecond) + timeout)
  end

  defp poll(fun, deadline) do
    if value = fun.() do
      value
    else
      if System.monotonic_time(:millisecond) >= deadline,
        do: ExUnit.Assertions.flunk("condition not reached within the deadline")

      Process.sleep(5)
      poll(fun, deadline)
    end
  end
end

defmodule Valimc.TestPlayer do
  @moduledoc """
  One socket player in a private world whose simulation ticks only the test
  drives (VMC-073): `scope/3` in setup, `save/3` for its saved state, `login/2`
  to join with a parked clock and `tick/2` for one owner tick.
  """
  import ExUnit.Assertions
  alias Valimc.Player.PlayerList
  alias Valimc.Player.State, as: PlayerState
  alias Valimc.TestClient, as: Client
  alias Valimc.World.Clock

  @doc """
  Midnight for a serial test, the hour restored after it: an undead mob burns
  by day, and a test waiting for its health to drop would pass by that alone.
  """
  def night do
    hour = Clock.snapshot().clocks["minecraft:overworld"].total_ticks
    :ok = Clock.configure({"minecraft:overworld", :ticks, 18_000})
    ExUnit.Callbacks.on_exit(fn -> Clock.configure({"minecraft:overworld", :ticks, hour}) end)
  end

  @doc """
  The server's ticks at `rate` a second for a serial test that waits for many
  (vanilla's `/tick rate`), restored after it.
  """
  def tick_rate(rate) do
    alias Valimc.World.TickRate
    %{rate: before} = TickRate.state()
    :ok = TickRate.set_rate(rate)
    ExUnit.Callbacks.on_exit(fn -> TickRate.set_rate(before) end)
  end

  @doc """
  A fresh `prefix`-named player with manual ticks and a private world near region
  `{x_base + n, z}`. `survival: {difficulty, natural_regeneration}` applies those
  world rules for the test.
  """
  def scope(prefix, {x_base, z}, opts \\ []) do
    nonce = System.unique_integer([:positive])
    name = prefix <> Integer.to_string(nonce)
    uuid = Valimc.Data.UUID.offline(name)
    Valimc.TestScope.isolate(uuid, player_ticks: :manual)
    base = Path.join(System.tmp_dir!(), "valimc-#{String.downcase(prefix)}-#{nonce}")
    key = {x_base + rem(nonce, 3_333) * 3, z}
    {rx, rz} = key
    old = Valimc.config(:world_path)
    rules = Clock.survival()

    with {difficulty, regeneration} <- Keyword.get(opts, :survival) do
      :ok = Clock.configure({:difficulty, difficulty, true})
      :ok = Clock.configure({:natural_regeneration, regeneration})
    end

    Application.put_env(:valimc, :world_path, base)

    ExUnit.Callbacks.on_exit(fn ->
      for p <- PlayerList.all(),
          p.name == name,
          do: DynamicSupervisor.terminate_child(Valimc.ConnectionSupervisor, p.pid)

      for {pid, _} <- Valimc.TestWorld.registered(key),
          do: DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)

      Application.put_env(:valimc, :world_path, old)

      if Keyword.has_key?(opts, :survival) do
        {difficulty, regeneration} = rules
        :ok = Clock.configure({:difficulty, difficulty, true})
        :ok = Clock.configure({:natural_regeneration, regeneration})
      end

      Valimc.TestScope.stop_neighbourhood(key,
        spawn: true,
        radius: Keyword.get(opts, :cleanup_radius, 1)
      )

      Valimc.TestScope.stop_players(base)
      Valimc.TestScope.await_checkpoints(base)
      File.rm_rf!(base)
    end)

    %{
      name: name,
      uuid: uuid,
      key: key,
      base: base,
      path: Valimc.Player.Storage.path(base, uuid),
      pose: %{x: rx * 128 + 40.5, y: 64.0, z: rz * 128 + 40.5, yaw: 0.0, pitch: 0.0}
    }
  end

  @doc "Write `player` (a pose and saved fields) with `inventory` as the saved player."
  def save(ctx, player, inventory) do
    {:ok, bytes} = PlayerState.encode(ctx.uuid, PlayerState.capture(player, inventory))
    File.mkdir_p!(Path.dirname(ctx.path))
    File.write!(ctx.path, bytes)
  end

  def state(pid), do: Valimc.TestConn.state(pid)

  @doc """
  Wait until the player's file holds the live state of the connection `pid`'s
  session: a frame has it, and a checkpoint covers that frame. Statistics cut a
  frame every second, so a slow disk's checkpoint is never the latest one.
  """
  def checkpointed(pid) do
    seq = Valimc.TestWait.until(fn -> committed(pid) end)

    Valimc.TestWait.until(fn ->
      send(pid, :save_player_now)
      Valimc.TestConn.state(pid).storage.checkpoint_seq >= seq
    end)
  end

  # The last frame's number once the frames hold the live state.
  defp committed(pid) do
    send(pid, :save_player_now)
    %{storage: storage} = state = Valimc.TestConn.state(pid)

    # A player's time played counts every tick (VMC-052a).
    timeless = &Map.reject(&1, fn {key, _} -> match?({:stats, _}, key) end)
    live = PlayerState.records(PlayerState.capture(state.player, state.inventory, state))
    if timeless.(live) == timeless.(storage.committed), do: storage.seq
  end

  @doc """
  The player's file once it satisfies `predicate`, asking the session of the
  connection `pid` for a checkpoint (`/save-all`) meanwhile (VMC-077i3).
  """
  def saved(%{path: path, uuid: uuid}, pid, predicate \\ fn _ -> true end) do
    Valimc.TestWait.until(fn ->
      send(pid, :save_player_now)

      with {:ok, bytes} <- File.read(path),
           {:ok, saved} <- PlayerState.decode(bytes, uuid),
           true <- predicate.(saved) do
        saved
      else
        _ -> false
      end
    end)
  end

  @doc "The connection's `%Valimc.Living{}`."
  def living(pid), do: state(pid).player.living

  @doc "Replace fields of the connection's living state (`fields`, or a function of it)."
  def put_living(pid, fields) do
    update = if is_function(fields, 1), do: fields, else: &struct!(&1, fields)

    Valimc.TestConn.replace(pid, fn s ->
      %{s | player: %{s.player | living: update.(s.player.living)}}
    end)
  end

  @doc "Retire the wall-clock tick, so only `tick/2` runs the owner's simulation."
  def park(pid) do
    Valimc.TestConn.replace(pid, fn s ->
      clock = %{
        s.simulation_clock
        | token: {s.simulation_clock.epoch, make_ref()},
          deadline: System.monotonic_time(:millisecond) + 60_000
      }

      %{s | simulation_clock: clock, player_ticks: :manual}
    end)
  end

  @doc """
  Join as the scope's player with a parked clock. `before_load` reads packets that
  precede the world (`fn client, pid -> client end`); `loaded: false` withholds the
  client's load acknowledgement.
  """
  def login(ctx, opts \\ []) do
    {_, client} = Client.login(ctx.name)
    pid = Valimc.TestWait.until(fn -> Enum.find(PlayerList.all(), &(&1.name == ctx.name)) end).pid
    park(pid)
    client = Keyword.get(opts, :before_load, fn client, _ -> client end).(client, pid)
    client = Client.load_world(client)
    loaded = Keyword.get(opts, :loaded, true)
    if loaded, do: Client.send_packet(client, :play, "player_loaded", <<>>)

    Valimc.TestWait.until(fn ->
      s = state(pid)
      not s.teleport_pending and (not loaded or Valimc.Player.Input.loaded?(s.player.input))
    end)

    ExUnit.Callbacks.on_exit(fn -> Client.close(client) end)
    {client, pid}
  end

  @doc """
  One owner tick with a single-use token, after which the clock is parked again.
  `settle: true` then waits for the player's geometry work, `:alive` only while
  the player lives, `:simulation` also for the owner's simulation step. Returns
  the token.
  """
  def tick(pid, settle \\ false) do
    before =
      Valimc.TestConn.replace(pid, fn s ->
        %{
          s
          | simulation_clock: %{
              s.simulation_clock
              | deadline: System.monotonic_time(:millisecond)
            }
        }
      end)

    send(pid, {:player_tick, before.simulation_clock.token})
    assert state(pid).simulation_clock.tick == before.simulation_clock.tick + 1
    park(pid)

    if settle do
      Valimc.TestWait.until(fn ->
        s = state(pid)

        (settle == :alive and s.life_stage != :alive) or settle != :simulation or
          not s.simulation_due
      end)
    end

    before.simulation_clock.token
  end

  def ticks(pid, count, settle \\ false), do: Enum.each(1..count, fn _ -> tick(pid, settle) end)
end

defmodule Valimc.TestBlocks do
  @moduledoc """
  Block reads and writes for tests through the fenced owner API (VMC-077a):
  `Valimc.World` has no raw block calls. A read or write of a chunk that is
  still generating waits for it, as the region generates the chunks it is
  asked about.
  """
  alias Valimc.World
  alias Valimc.World.Region

  @doc "The block at `position`, read by its owner (`Region.observe_blocks/2`)."
  def get(position) do
    {_owner, view} = observe(position)
    view.blocks[position]
  end

  @doc """
  Write `block` at `position` at the fence it was read at: `:ok` or `{:error,
  reason}`. A block entity type ValiMC does not model is written without its
  record, as fixtures need.
  """
  def set(position, block, attempts \\ 3) do
    {owner, view} = observe(position)

    case Region.set_blocks(owner, view.fence, %{position => block}, MapSet.new([position])) do
      {:ok, _revision} -> :ok
      {:error, :stale_revision} when attempts > 0 -> set(position, block, attempts - 1)
      error -> error
    end
  end

  @doc "Remove the block at `position` as creative destruction does (keeping contained fluid)."
  def remove(position) do
    {owner, view} = observe(position)
    deadline = System.monotonic_time(:millisecond) + Valimc.Txn.Permits.window(250)

    case Region.destroy_block(owner, view.fence, position, deadline) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  defp observe({x, _, z} = position) do
    key = Valimc.Data.Grid.region_key(Valimc.Data.Grid.chunk_key(x, z))

    Valimc.TestWait.until(
      fn ->
        with {:ok, owner} <- Valimc.TestWorld.owner(key),
             {:ok, view} <- Region.observe_blocks(owner, [position]) do
          {owner, view}
        else
          {:error, {:retry, _}} ->
            nil
        end
      end,
      120_000
    )
  end
end

defmodule Valimc.TestWorld do
  @moduledoc """
  World routing for tests (VMC-077j): sections named by plain keys `{sx, sz}`
  of the test process's dimension (the overworld unless it set one), by
  addresses `{dimension, {sx, sz}}` or by section keys `{dimension, sx, sz}`.
  """
  alias Valimc.World

  def section({_, _, _} = key), do: key
  def section({dimension, {sx, sz}}) when is_atom(dimension), do: {dimension, sx, sz}

  def section({sx, sz}) when is_integer(sx) and is_integer(sz),
    do: {Valimc.World.Dimension.current(), sx, sz}

  def owner(key), do: World.owner(section(key))
  def existing_owner(key), do: World.existing_owner(section(key))

  # A section admitted beside another joins its group, which can retire the
  # group the call reached: ask again, as every caller does.
  def item_owner(key, tries \\ 100) do
    case World.item_owner(section(key)) do
      {:error, {:retry, :region_restarting}} when tries > 0 ->
        Process.sleep(5)
        item_owner(key, tries - 1)

      answer ->
        answer
    end
  end

  def region(key), do: World.region(section(key))
  def lookup(key), do: World.Directory.lookup(section(key))
  def admit(key), do: World.Directory.admit(section(key))
  def registered(key), do: Registry.lookup(Valimc.RegionRegistry, section(key))
  def item_snapshot(key), do: World.item_snapshot(section(key))
  def chunk(chunk), do: World.chunk(Valimc.World.Dimension.current(), chunk)

  # The first `limit` of `keys` a connection could send now, as it reads them.
  def sendable(keys, limit) do
    keys
    |> Enum.flat_map(fn key ->
      case World.stream_source(section(Valimc.Data.Grid.region_key(key))) do
        {pid, table, _} ->
          for k <- World.generated(table, [key]), do: {k, World.chunk_source(table, k, pid)}

        nil ->
          []
      end
    end)
    |> Enum.take(limit)
  end

  def subscribe(keys, previous),
    do: World.subscribe(MapSet.new(keys, &section/1), MapSet.new(previous, &section/1))

  def visible_items(keys, chunks), do: World.visible_items(MapSet.new(keys, &section/1), chunks)
end

defmodule Valimc.TestMenu do
  @moduledoc """
  The click engine (`Valimc.Menus.Click`) at inventory addresses, in the shape
  inventory tests use: `plan/4` gives `{:ok, inventory, drops}`, `click/4`
  `{:ok, inventory}` and refuses drops. The open grid picks the menu.
  """
  alias Valimc.Menus.{Menu, Click}

  def plan(inventory, action, address, button) do
    menu = Menu.crafting(inventory)

    case Click.plan(menu, nil, inventory, action, wire(menu, address), button) do
      {:ok, nil, next, drops} -> {:ok, next, drops}
      error -> error
    end
  end

  def click(inventory, action, address, button) do
    case plan(inventory, action, address, button) do
      {:ok, next, []} -> {:ok, next}
      {:ok, _, [_ | _]} -> {:error, :world_drop_required}
      error -> error
    end
  end

  defp wire(%{kind: :table}, {:table, index}), do: index + 1
  defp wire(%{kind: :table}, slot) when slot in 9..44, do: slot + 1
  defp wire(_menu, slot), do: slot
end
