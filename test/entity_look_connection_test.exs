defmodule Valimc.EntityLookConnectionTest do
  @moduledoc "What a player sees and hears of entities, over sockets (VMC-097a)."
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Entity.Body
  alias Valimc.Protocol.{CombatPackets, Data, Wire}
  alias Valimc.TestClient, as: Client

  defp join(prefix) do
    name = prefix <> Integer.to_string(System.unique_integer([:positive]))
    {_, client} = Client.login(name)
    on_exit(fn -> Client.close(client) end)
    client = Client.load_world(client)
    pid = Enum.find(Valimc.Player.PlayerList.all(), &(&1.name == name)).pid
    {client, pid, name}
  end

  defp command(client, input),
    do: Client.send_packet(client, :play, "chat_command", Wire.string(input))

  # The entity data of the next entity that spawns with some.
  defp spawned(client) do
    {body, client} = Client.await(client, :play, "add_entity")
    {id, _} = Wire.take_varint(body)
    data(client, id)
  end

  defp data(client, id) do
    {body, client} = Client.await(client, :play, "set_entity_data")

    case Wire.take_varint(body) do
      {^id, data} -> {id, data, client}
      _ -> data(client, id)
    end
  end

  test "a glow, a shown name and silence hold for a mob and an item, and end" do
    {client, _pid, _name} = join("Look")
    marks = "Glowing:1b,Silent:1b,CustomNameVisible:1b,CustomName:'Dot'"

    client = command(client, "summon sheep ~2 ~ ~ {NoAI:1b,Tags:[shown],#{marks}}")
    {id, data, client} = spawned(client)
    assert <<0, 0, 0x40, _::binary>> = data
    assert :binary.match(data, <<3, 8, 1, 4, 8, 1>>) != :nomatch

    client = command(client, "data merge entity @e[tag=shown,limit=1] {Glowing:0b,Silent:0b}")
    assert {^id, <<0, 0, 0, 4, 8, 0, 255>>, client} = data(client, id)

    item = "Item:{id:stone},PickupDelay:32767s,Tags:[dropped]"
    client = command(client, "summon item ~2 ~ ~ {#{item},#{marks}}")
    {id, data, client} = spawned(client)
    assert <<0, 0, 0x40, 2, 6, 1, _::binary>> = data
    assert :binary.match(data, <<3, 8, 1, 4, 8, 1>>) != :nomatch

    client = command(client, "data merge entity @e[tag=dropped,limit=1] {Glowing:0b}")
    assert {^id, <<0, 0, 0, 2, 6, 1, _::binary>>, _client} = data(client, id)
  end

  test "a sound vanilla ties to a mob follows it; a silent one makes only those" do
    name = fn {id, _} -> Data.name(:play, :clientbound, id) end
    at = %{x: 1.0, y: 64.0, z: 1.0}
    shorn = {:sound, "minecraft:entity.sheep.shear", "player", 1.0, 1.0, 5}
    bleat = {:sound, "minecraft:entity.sheep.ambient", "neutral", 1.0, 1.0, 5}
    step = {:sound, "minecraft:entity.goat.step", "neutral", 0.15, 1.0, 5}

    assert name.(Body.event_packet(9, shorn, at)) == "sound_entity"
    assert name.(Body.event_packet(9, bleat, at)) == "sound"
    assert name.(Body.event_packet(9, step, at)) == "sound"
    assert name.(Body.event_packet(9, put_elem(step, 3, 2.0), at)) == "sound_entity"

    {_, payload} = CombatPackets.sound_from(300, "minecraft:entity.frog.eat", 6, 2.0, 1.0, 7)
    payload = IO.iodata_to_binary(payload)
    {_sound, rest} = Wire.take_varint(payload)
    assert <<6, rest::binary>> = rest
    assert {300, <<2.0::float-32, 1.0::float-32, 7::signed-64>>} = Wire.take_varint(rest)

    silent = %{preserved: "{Silent:1b}"}
    assert Body.heard([shorn, bleat, {:event, 2}], silent) == [shorn, {:event, 2}]
    assert Body.heard([shorn, bleat], %{preserved: nil}) == [shorn, bleat]
  end
end
