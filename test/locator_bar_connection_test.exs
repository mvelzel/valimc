defmodule Valimc.LocatorBarConnectionTest do
  @moduledoc """
  The locator bar over sockets (VMC-097g): two players see each other on it,
  over a death, a reconnection and the rule off and on; `/waypoint` changes an
  icon that stays; and a mob a command gives a range is on it too. Which packets
  a step gives is the stage `waypoints`'.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, Food, GameMode, PlayerList}
  alias Valimc.Protocol.{Data, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestScope, TestWait}
  alias Valimc.World.{GameRules, Waypoints}

  defp join(name) do
    {_, client} = Client.login(name)
    on_exit(fn -> Client.close(client) end)
    client = Client.load_world(client)
    Client.send_packet(client, :play, "player_loaded", <<>>)
    pid = Enum.find(PlayerList.all(), &(&1.name == name)).pid
    TestWait.until(fn -> not TestConn.state(pid).teleport_pending end)
    {client, pid}
  end

  defp name(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))
  defp player(pid), do: TestConn.state(pid).player

  defp command(client, input, key) do
    client = Client.send_packet(client, :play, "chat_command", Wire.string(input))
    until(client, &(&1 == "system_chat" and :binary.match(&2, key) != :nomatch))
  end

  # What it is told of waypoints on the way is kept for `told/3`.
  defp until(client, find, deadline \\ System.monotonic_time(:second) + 15) do
    assert System.monotonic_time(:second) < deadline
    {id, body, client} = Client.read(client)
    packet = Data.name(:play, :clientbound, id)
    client = Client.auto_reply(client, :play, packet, body)
    if packet == "waypoint", do: Process.put(client.socket, heard(client) ++ [body])
    if find.(packet, body), do: client, else: until(client, find, deadline)
  end

  # All it was sent so far is read (a teleport confirmed), and forgotten.
  defp settle(client) do
    client = Client.send_packet(client, :play, "ping_request", <<1::64>>)
    client = until(client, fn name, _ -> name == "pong_response" end)
    Process.put(client.socket, [])
    client
  end

  defp heard(client), do: Process.get(client.socket, [])

  # The client past the next packet about the waypoint `uuid`, which must be `expected`.
  defp told(client, uuid, expected) do
    about = &(binary_part(&1, 2, 16) == uuid)

    client =
      if Enum.any?(heard(client), about),
        do: client,
        else: until(client, fn name, body -> name == "waypoint" and about.(body) end)

    packet = Enum.find(heard(client), about)
    Process.put(client.socket, List.delete(heard(client), packet))
    <<operation, 1, _::binary-16, rest::binary>> = packet
    {style, rest} = Wire.take_string(rest)

    {color, rest} =
      case rest do
        <<1, color::24, rest::binary>> -> {color, rest}
        <<0, rest::binary>> -> {nil, rest}
      end

    told = {elem({:track, :untrack, :update}, operation), style, color, place(rest)}
    assert match?(^expected, told) or (is_function(expected) and expected.(told)), inspect(told)
    client
  end

  defp place(<<0>>), do: :empty
  defp place(<<3, angle::float-32>>), do: {:azimuth, angle}

  defp place(<<kind, rest::binary>>) do
    {numbers, <<>>} =
      Enum.map_reduce(1..if(kind == 1, do: 3, else: 2), rest, fn _, rest ->
        {<<n::signed-32>>, rest} =
          rest |> Wire.take_varint() |> then(&{<<elem(&1, 0)::32>>, elem(&1, 1)})

        {n, rest}
      end)

    {elem({:block, :chunk}, kind - 1), List.to_tuple(numbers)}
  end

  @plain "minecraft:default"
  @gone {:untrack, @plain, nil, :empty}

  defp block(pid) do
    %{x: x, y: y, z: z} = player(pid)
    {:block, {floor(x), floor(y), floor(z)}}
  end

  defp move(pid, dx) do
    at = player(pid) |> Map.take([:x, :y, :z, :yaw, :pitch]) |> Map.update!(:x, &(&1 + dx))
    :ok = TestConn.teleport(pid, at)
  end

  test "two players see each other until one hides, dies, leaves or the rule goes off" do
    on_exit(fn -> GameRules.set(:locator_bar, true) end)
    {ann_name, bob_name} = {name("Ann"), name("Bob")}
    {ann, ann_pid} = join(ann_name)
    {bob, bob_pid} = join(bob_name)
    {ann_id, bob_id} = {player(ann_pid).uuid, player(bob_pid).uuid}

    ann = told(ann, bob_id, {:track, @plain, nil, block(bob_pid)})
    bob = told(bob, ann_id, {:track, @plain, nil, block(ann_pid)})

    # As far as it is, so much is told.
    at = block(bob_pid)
    move(bob_pid, 5_000.0)
    ann = told(ann, bob_id, &match?({:track, _, _, {:azimuth, _}}, &1))
    move(bob_pid, -5_000.0)
    ann = told(ann, bob_id, {:track, @plain, nil, at})
    assert length(Waypoints.rows(:overworld)) == 2

    # An icon of its own, which a death keeps.
    ann = command(ann, "waypoint list", "commands.waypoint.list.success")
    ann = command(ann, "waypoint modify #{bob_name} color red", "commands.waypoint.modify.color")
    [red, bow] = [{:track, @plain, 0xFF5555, at}, {:track, "minecraft:bowtie", 0xFF5555, at}]
    ann = ann |> told(bob_id, @gone) |> told(bob_id, red)
    style = "waypoint modify #{bob_name} style set bowtie"
    ann = command(ann, style, "commands.waypoint.modify.style")
    ann = ann |> told(bob_id, @gone) |> told(bob_id, bow)

    # Sneaking hides it.
    bob = settle(bob)
    TestWait.until(fn -> not TestConn.state(bob_pid).teleport_pending end)
    Client.send_packet(bob, :play, "player_input", <<0x20>>)
    ann = told(ann, bob_id, @gone)
    Client.send_packet(bob, :play, "player_input", <<0>>)
    ann = told(ann, bob_id, bow)

    :ok = GameRules.set(:locator_bar, false)
    ann = told(ann, bob_id, @gone)
    :ok = GameRules.set(:locator_bar, true)
    ann = told(ann, bob_id, bow)

    bob = Client.send_packet(bob, :play, "chat_command", Wire.string("kill"))
    TestWait.until(fn -> TestConn.state(bob_pid).life_stage == :dead end)
    Client.send_packet(bob, :play, "client_command", Wire.varint(0))
    ann = told(ann, bob_id, @gone)
    ann = told(ann, bob_id, &match?({:track, "minecraft:bowtie", 0xFF5555, {:block, _}}, &1))
    # The one who died has the others back too.
    bob = told(bob, ann_id, @gone)
    bob = told(bob, ann_id, {:track, @plain, nil, block(ann_pid)})

    Client.close(bob)
    ann = told(ann, bob_id, @gone)
    assert [_] = Waypoints.rows(:overworld)
    TestWait.until(fn -> PlayerList.find(bob_id) == nil end)
    {bob, _} = join(bob_name)
    # This world keeps no players' files.
    told(ann, bob_id, &match?({:track, @plain, nil, {:block, _}}, &1))
    told(bob, ann_id, {:track, @plain, nil, block(ann_pid)})
  end

  test "a mob with a range is on it, with its icon, until it dies" do
    # A death takes its section's ticks.
    ctx = TestPlayer.scope("Ann", {184_000, 1_237})
    TestScope.isolate(TestScope.neighborhood(ctx.key), item_simulation: true)

    player =
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(:creative),
        abilities: Abilities.for_mode(:creative),
        motion: %Valimc.Player.Motion{on_ground: true},
        living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
        last_death: nil,
        food: %Food{}
      })

    TestPlayer.save(ctx, player, Inventory.new())
    {ann, ann_pid} = TestPlayer.login(ctx)
    %{x: x, y: y, z: z} = player(ann_pid)
    at = {floor(x), floor(y), floor(z) + 3}
    range = ~s(attributes:[{id:"minecraft:waypoint_transmit_range",base:100.0}])
    pig = "@e[type=pig,tag=shown,limit=1]"

    ann =
      command(ann, "summon pig ~ ~ ~3 {NoAI:1b,Tags:[shown],#{range}}", "commands.summon.success")

    {_, _, uuid} = mob = TestWait.until(&shown/0)
    assert {^at, nil, _} = mob
    ann = told(ann, uuid, {:track, @plain, nil, {:block, at}})
    ann = command(ann, "waypoint list", "commands.waypoint.list.success")
    ann = command(ann, "waypoint modify #{pig} color hex 3F6", "commands.waypoint.modify.color")
    ann = ann |> told(uuid, @gone) |> told(uuid, {:track, @plain, 0x33FF66, {:block, at}})
    ann = command(ann, "data get entity #{pig} locator_bar_icon", "minecraft:default")

    base = "attribute #{pig} waypoint_transmit_range base set"
    ann = command(ann, base <> " 2", "commands.attribute.base_value.set.success")
    ann = told(ann, uuid, @gone)
    ann = command(ann, base <> " 200", "commands.attribute.base_value.set.success")
    ann = told(ann, uuid, {:track, @plain, 0x33FF66, {:block, at}})

    # The next section goes on with it: its place moves, and it never goes.
    ann = command(ann, "tp #{pig} ~100 ~ ~3", "commands.teleport.success")
    ann = told(ann, uuid, &match?({:track, @plain, 0x33FF66, {_, _}}, &1))
    Process.sleep(500)
    assert {{east, _, _}, 0x33FF66, ^uuid} = shown()
    assert east == elem(at, 0) + 100
    ann = command(ann, "tp #{pig} ~ ~ ~3", "commands.teleport.success")
    ann = told(ann, uuid, {:track, @plain, 0x33FF66, {:block, at}})
    ann = Client.send_packet(ann, :play, "chat_command", Wire.string("kill #{pig}"))
    told(ann, uuid, @gone)
    assert TestWait.until(fn -> shown() == nil end)

    # A player's own icon is in its file.
    ann = command(ann, "waypoint modify @s color red", "commands.waypoint.modify.color")
    icon = %{style: @plain, color: 0xFF5555}
    assert TestPlayer.saved(ctx, ann_pid, &(&1.waypoint_icon == icon))

    # And what `/posteffect` gave it, which it sees again when it comes back.
    send = &Client.send_packet(ann, :play, "chat_command", Wire.string(&1))
    send.("posteffect add @s minecraft:invert")
    assert TestPlayer.saved(ctx, ann_pid, &(&1.post_effects == ["minecraft:invert"]))
    Client.close(ann)
    assert TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    {_, ann} = Client.login(ctx.name)
    {body, ann} = Client.await(ann, :play, "post_effects")
    assert :binary.match(body, "minecraft:invert") != :nomatch
    Client.close(ann)
  end

  test "only the living are waypoints" do
    {ann, _} = join(name("Ann"))
    ann = command(ann, "summon armor_stand ~ ~ ~3 {Tags:[stand]}", "commands.summon.success")
    ann = command(ann, "summon tnt_minecart ~ ~ ~3 {Tags:[cart]}", "commands.summon.success")
    stand = "@e[tag=stand,limit=1]"
    ann = command(ann, "waypoint modify #{stand} color reset", "waypoint.modify.color.reset")
    ann = command(ann, "waypoint modify #{stand} color hex 12", "argument.hexcolor.invalid")

    ann =
      command(
        ann,
        "waypoint modify @e[tag=cart,limit=1] style reset",
        "argument.waypoint.invalid"
      )

    ann = command(ann, "kill #{stand}", "commands.kill.success")
    command(ann, "kill @e[tag=cart]", "commands.kill.success")
  end

  # The mob's row: `{block, colour, uuid}`.
  defp shown do
    Enum.find_value(Waypoints.rows(:overworld), fn row ->
      with {:section, _} <- elem(row, 1) do
        {x, y, z} = elem(row, 4)
        {{floor(x), floor(y), floor(z)}, elem(elem(row, 7), 1), elem(elem(row, 0), 1)}
      else
        _ -> nil
      end
    end)
  end
end
