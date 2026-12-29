defmodule Valimc.PlaceConnectionTest do
  use ExUnit.Case, async: false
  # `/place` over sockets in a flat world (VMC-053): templates, features and
  # jigsaws through the region owners; structures need noise terrain.
  @moduletag :tcp
  alias Valimc.TestClient, as: Client
  alias Valimc.Protocol.Wire

  defp name(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  defp command(client, input, key) do
    Client.send_packet(client, :play, "chat_command", Wire.string(input))
    {body, client} = Client.await(client, :play, "system_chat")

    # A command that does not parse says where on a second line.
    client = if key =~ "argument.", do: Client.sync(client), else: client

    assert :binary.match(body, key) != :nomatch,
           "#{input}: #{inspect(body, binaries: :as_strings, limit: :infinity)}"

    client
  end

  test "templates, features and jigsaws change the world; structures refuse in flat worlds" do
    {_, client} = Client.login(name("Place"))
    on_exit(fn -> Client.close(client) end)
    client = Client.load_world(client)
    air = Valimc.Data.Blocks.default_state("air")

    client =
      command(
        client,
        "place template minecraft:igloo/top 8 64 8",
        "commands.place.template.success"
      )

    placed =
      for x <- 8..14, y <- 64..68, z <- 8..15, Valimc.TestBlocks.get({x, y, z}) != air, do: 1

    assert length(placed) > 20

    client =
      command(client, "place template minecraft:nope 8 64 8", "commands.place.template.invalid")

    client =
      command(client, "place feature minecraft:oak 20 64 4", "commands.place.feature.success")

    assert Valimc.TestBlocks.get({20, 64, 4}) == Valimc.Data.Blocks.default_state("oak_log")
    client = command(client, "place structure minecraft:igloo", "not supported yet")
    # A town centre holds a bell and other block entities ValiMC keeps as data.
    client =
      command(
        client,
        "place jigsaw minecraft:village/plains/town_centers minecraft:bottom 1 8 64 40",
        "commands.place.jigsaw.success"
      )

    client =
      command(
        client,
        "place jigsaw minecraft:nope minecraft:bottom 2",
        "argument.resource.not_found"
      )

    client =
      command(client, "place structure minecraft:nope", "argument.resource.not_found")

    # An igloo's basement: its stand holds the splash potion its template gives
    # it (VMC-094), in the entry the block got as it was placed.
    _client =
      command(
        client,
        "place template minecraft:igloo/bottom 40 64 8",
        "commands.place.template.success"
      )

    {:ok, owner} = Valimc.TestWorld.owner({0, 0})
    %{containers: containers, block_entities: kept} = Valimc.TestRegion.section(owner)

    assert [{at, brewing}] =
             for({at, %{brewing: brewing}} <- containers.entries, do: {at, brewing})

    assert Enum.any?(Tuple.to_list(brewing.slots))
    refute is_map_key(kept.entries, at)
  end

  test "fillbiome changes biome cells and resends them" do
    {_, client} = Client.login(name("Biome"))
    on_exit(fn -> Client.close(client) end)
    client = Client.load_world(client)

    Client.send_packet(
      client,
      :play,
      "chat_command",
      Wire.string("fillbiome 0 64 0 8 68 8 minecraft:desert")
    )

    # As in vanilla, viewers get the biomes before the command's feedback.
    {_, client} = Client.await(client, :play, "chunks_biomes")
    {body, client} = Client.await(client, :play, "system_chat")
    assert :binary.match(body, "commands.fillbiome.success.count") != :nomatch

    # Readers of the published chunk (rain) see the new biome too.
    snapshot = Valimc.World.View.row(Valimc.World.View.new(), {0, 0})

    assert Valimc.Native.snapshot_biome(snapshot, 0, 64, 0) ==
             Valimc.Protocol.Data.registry_id("minecraft:worldgen/biome", "minecraft:desert")

    client =
      command(client, "fillbiome 0 64 0 8 68 8 minecraft:desert", "commands.fillbiome.no_changes")

    _client =
      command(client, "fillbiome 0 0 0 200 200 200 minecraft:desert", "commands.fillbiome.toobig")
  end
end
