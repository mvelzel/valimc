defmodule Valimc.MannequinConnectionTest do
  @moduledoc "A mannequin over the wire: summoned, picked by an operator and killed (VMC-053r6)."
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client
  alias Valimc.TestPlayer

  setup do
    ctx = TestPlayer.scope("Doll", {76_000, 1530})
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)

    player =
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(:creative),
        abilities: Valimc.Player.Abilities.for_mode(:creative)
      })

    TestPlayer.save(ctx, player, %{Inventory.new() | infinite_materials: true})
    {client, _pid} = TestPlayer.login(ctx)
    on_exit(fn -> Client.close(client) end)
    %{client: client}
  end

  defp run(client, command),
    do: Client.send_packet(client, :play, "chat_command", Wire.string(command))

  defp pick(client, id, data),
    do: Client.send_packet(client, :play, "pick_item_from_entity", [Wire.varint(id), <<data>>])

  defp told(client, key) do
    {body, client} = Client.await(client, :play, "system_chat")
    if body =~ key, do: {body, client}, else: told(client, key)
  end

  defp data_of(client, id) do
    {body, client} = Client.await(client, :play, "set_entity_data")
    if match?({^id, _}, Wire.take_varint(body)), do: {body, client}, else: data_of(client, id)
  end

  defp died(client, id) do
    {body, client} = Client.await(client, :play, "entity_event")
    if body == <<id::32, 3>>, do: client, else: died(client, id)
  end

  test "whom it shows comes with it, and an operator who picks it with its data is told", ctx do
    profile = ~s({name:"Alex",properties:[{name:"textures",value:"c2tpbg=="}]})
    summon = "summon mannequin ~ ~ ~2 {NoGravity:1b,description:Guard,profile:#{profile}}"
    client = run(ctx.client, summon)
    {spawn, client} = Client.await(client, :play, "add_entity")
    {id, <<_uuid::128, rest::binary>>} = Wire.take_varint(spawn)
    {type, _} = Wire.take_varint(rest)
    assert type == Valimc.Data.EntityTypes.id("minecraft:mannequin")

    {data, client} = data_of(client, id)
    assert data =~ "Alex" and data =~ "c2tpbg==" and data =~ "Guard"

    # Without its data nothing is said; the next message is the second pick's.
    client = client |> pick(id, 0) |> pick(id, 1)
    {told, client} = told(client, "commands.fetchprofile")
    assert told =~ "commands.fetchprofile.entity.success" and told =~ "Alex"

    client =
      run(client, "data merge entity @e[type=mannequin,distance=..4,limit=1] {pose:sleeping}")

    {_, client} = data_of(client, id)
    client = run(client, "kill @e[type=mannequin,distance=..4]")
    # Its last breath, as any living entity's (`LivingEntity.die`).
    client = died(client, id)
    {gone, _client} = Client.await(client, :play, "remove_entities")
    assert gone == <<1>> <> Wire.varint(id)
  end
end
