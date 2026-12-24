defmodule Valimc.TrialsConnectionTest do
  @moduledoc """
  A trial spawner with a player before it and another who watches
  (VMC-034u): what both are told of a trial that starts, that the player's bad
  omen makes ominous, what hangs over them then, and an egg on the spawner; and
  a vault the player opens (VMC-034v). What a trial or a vault does tick by tick
  is the stages' `trial_spawners` and `vaults`, what outlives a crash
  `Valimc.TrialsRegionTest`'s.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.{Blocks, EffectTypes, EntityTypes, NBT}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, Food, GameMode, Statistics}
  alias Valimc.Protocol.{Data, ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.Text.{Reader, Snbt}
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.{BlockEntities, Region}

  @type_id Types.type_named("minecraft:trial_spawner")
  @trial """
  {normal_config:{spawn_range:3,total_mobs:2f,simultaneous_mobs:2f,ticks_between_spawn:1,
    spawn_potentials:[{weight:1,data:{entity:{id:"minecraft:husk",NoAI:1b}}}]},
   ominous_config:{spawn_range:3,total_mobs:1f,simultaneous_mobs:1f,ticks_between_spawn:1,
    spawn_potentials:[{weight:1,data:{entity:{id:"minecraft:stray",NoAI:1b}}}]}}
  """

  setup do
    ctx = TestPlayer.scope("Trial", {162_000, 991}, survival: {2, false})
    TestScope.isolate(TestScope.neighborhood(ctx.key), item_simulation: true)
    TestPlayer.night()
    TestPlayer.tick_rate(200)
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    Map.put(ctx, :at, {x, 64, z + 4})
  end

  # A player's saved state in `mode`.
  defp standing(pose, mode) do
    Map.merge(pose, %{
      game_mode: GameMode.new(mode),
      abilities: Abilities.for_mode(mode),
      motion: %Valimc.Player.Motion{on_ground: true},
      living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
      last_death: nil,
      food: %Food{}
    })
  end

  # A creative player beside them, whom no trial counts.
  defp watcher(ctx) do
    other = TestPlayer.scope("Watcher", {162_000, 991})
    Application.put_env(:valimc, :world_path, ctx.base)
    other = %{other | base: ctx.base, path: Valimc.Player.Storage.path(ctx.base, other.uuid)}
    pose = %{ctx.pose | x: ctx.pose.x + 1.0}
    TestPlayer.save(other, standing(pose, :creative), Inventory.new())
    TestPlayer.login(other)
  end

  defp place(ctx) do
    waiting = Blocks.state("trial_spawner", %{"trial_spawner_state" => "waiting_for_players"})
    :ok = TestBlocks.set(ctx.at, waiting)
    {tag, _} = Snbt.parse_compound(Reader.new(@trial))
    {:ok, nbt} = BlockEntities.encode_nbt(tag)
    {:ok, owner} = TestWorld.owner(ctx.key)
    {:ok, :applied} = Region.put_block_entities(owner, %{ctx.at => {@type_id, nbt}})
  end

  defp face(ctx) do
    properties = Map.new(Blocks.properties(TestBlocks.get(ctx.at)))
    {properties["trial_spawner_state"], properties["ominous"]}
  end

  # The client past the first of what `find` recognizes in each packet, for all
  # of `wanted`, in whatever order they come.
  defp told(client, wanted),
    do: told(client, MapSet.new(wanted), System.monotonic_time(:second) + 20)

  defp told(client, wanted, until) do
    cond do
      MapSet.size(wanted) == 0 ->
        client

      System.monotonic_time(:second) > until ->
        flunk("never told #{inspect(MapSet.to_list(wanted))}")

      true ->
        {id, body, client} = Client.read(client)
        packet = Data.name(:play, :clientbound, id)
        client = Client.auto_reply(client, :play, packet, body)
        told(client, MapSet.delete(wanted, seen(packet, body)), until)
    end
  end

  defp seen("level_event", <<event::32, at::binary-size(8), data::signed-32, 0>>),
    do: {:event, event, at, data}

  defp seen("add_entity", body) do
    {_, <<_uuid::binary-size(16), body::binary>>} = Wire.take_varint(body)
    {type, _} = Wire.take_varint(body)
    {:spawned, type}
  end

  defp seen("block_entity_data", <<at::binary-size(8), body::binary>>) do
    {_type, nbt} = Wire.take_varint(body)
    {:ok, {:compound, fields}} = NBT.decode(nbt)

    case fields do
      %{"spawn_data" => {:compound, %{"entity" => {:compound, %{"id" => {:string, id}}}}}} ->
        {:shows, at, id}

      %{"shared_data" => {:compound, shared}} ->
        {:vault, at, is_map_key(shared, "display_item"), is_map_key(shared, "connected_players")}

      _ ->
        nil
    end
  end

  defp seen("sound", <<0, body::binary>>), do: {:sound, elem(Wire.take_string(body), 0)}

  defp seen("swing_animation", body) do
    {id, <<hand, _type_and_duration::binary>>} = Wire.take_varint(body)
    {:swing, id, hand}
  end

  defp seen(packet, _body), do: packet

  defp use_on(client, at, sequence) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(at),
      Wire.varint(2),
      <<0.5::float-32, 0.5::float-32, 0.0::float-32, 0, 0>>,
      Wire.varint(sequence)
    ])
  end

  test "a trial starts, turns ominous, and an egg gives it another mob", ctx do
    slots = %{36 => ItemStack.new("pig_spawn_egg", 2)}
    TestPlayer.save(ctx, standing(ctx.pose, :survival), %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    {watcher, _} = watcher(ctx)
    at = Wire.position(ctx.at)
    husk = EntityTypes.id("minecraft:husk")
    place(ctx)

    # Found: one player, said as the number of those found.
    started = [
      {:event, 3013, at, 1},
      {:shows, at, "minecraft:husk"},
      {:event, 3011, at, 0},
      {:spawned, husk}
    ]

    [client, watcher] = for c <- [client, watcher], do: told(c, started)
    TestWait.until(fn -> face(ctx) == {"active", "false"} end)

    # Bad omen near it becomes the trial's, for 15 minutes a level.
    omen = EffectTypes.id("bad_omen")
    {:ok, _} = TestConn.add_effect(pid, omen, [{60_000, 1, false, true, true}])
    eye = Wire.position({floor(ctx.pose.x), 65, floor(ctx.pose.z)})
    stray = EntityTypes.id("minecraft:stray")
    hanging = EntityTypes.id("minecraft:ominous_item_spawner")

    ominous = [
      {:event, 3020, eye, 0},
      {:event, 3020, at, 1},
      "remove_entities",
      {:shows, at, "minecraft:stray"},
      {:spawned, stray},
      {:spawned, hanging}
    ]

    [client, watcher] = for c <- [client, watcher], do: told(c, ominous)
    TestWait.until(fn -> face(ctx) == {"active", "true"} end)
    effects = TestPlayer.state(pid).player.living.effects
    refute is_map_key(effects, omen)
    assert [{duration, 0, _, _, _}] = effects[EffectTypes.id("trial_omen")]
    assert duration in 35_000..36_000

    # An egg starts it over with its own mob.
    use_on(client, ctx.at, 1)
    pig = EntityTypes.id("minecraft:pig")
    for c <- [client, watcher], do: told(c, [{:shows, at, "minecraft:pig"}, {:spawned, pig}])
    assert TestPlayer.state(pid).inventory.slots[36].count == 1
  end

  test "a vault takes a key, pays, and takes no other from the same player", ctx do
    ctx = %{ctx | at: put_elem(ctx.at, 2, elem(ctx.at, 2) - 1)}
    slots = %{36 => ItemStack.new("trial_key", 3), 37 => ItemStack.new("stick")}
    TestPlayer.save(ctx, standing(ctx.pose, :survival), %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    {watcher, _} = watcher(ctx)
    at = Wire.position(ctx.at)
    state = fn -> Map.new(Blocks.properties(TestBlocks.get(ctx.at)))["vault_state"] end
    id = TestPlayer.state(pid).player.entity_id
    :ok = TestBlocks.set(ctx.at, Blocks.default_state("vault"))

    woke = [{:event, 3015, at, 0}, {:vault, at, true, true}]
    client = told(client, woke)
    # The watcher keeps it awake too.
    watcher = told(watcher, [{:vault, at, true, true}])

    paid = [
      {:swing, id, 0},
      {:sound, "minecraft:block.vault.insert_item"},
      {:sound, "minecraft:block.vault.open_shutter"},
      {:event, 3017, at, 0},
      {:spawned, EntityTypes.id("minecraft:item")},
      {:sound, "minecraft:block.vault.eject_item"},
      {:sound, "minecraft:block.vault.close_shutter"}
    ]

    use_on(client, ctx.at, 1)
    [client, watcher] = for c <- [client, watcher], do: told(c, paid)
    TestWait.until(fn -> state.() == "active" end)
    held = fn -> TestPlayer.state(pid).inventory.slots[36].count end
    assert held.() == 2

    # It is awake for the watcher, not for whom it paid.
    use_on(client, ctx.at, 2)
    refused = [{:swing, id, 0}, {:sound, "minecraft:block.vault.reject_rewarded_player"}]
    [client, _] = for c <- [client, watcher], do: told(c, refused)
    assert held.() == 2

    # The statistics screen, which counts the one it took.
    Client.send_packet(client, :play, "client_command", Wire.varint(1))
    told(client, ["award_stats"])
    key = {:used, ItemStack.new("trial_key").item_id}
    assert Statistics.get(TestPlayer.state(pid), key) == 1
  end
end
