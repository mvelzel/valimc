defmodule Valimc.TrialsConnectionTest do
  @moduledoc """
  A trial spawner with a player before it and another who watches
  (VMC-034u): what both are told of a trial that starts, that the player's bad
  omen makes ominous, what hangs over them then, and an egg on the spawner. What
  a trial does tick by tick is the `trial_spawners` stage's, what outlives
  a crash `Valimc.TrialsRegionTest`'s.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.{Blocks, EffectTypes, EntityTypes, NBT}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, Food, GameMode}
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
    pose = %{ctx.pose | z: ctx.pose.z - 3.0}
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
    {@type_id, nbt} = Wire.take_varint(body)
    {:ok, {:compound, fields}} = NBT.decode(nbt)

    with %{"spawn_data" => {:compound, %{"entity" => {:compound, %{"id" => {:string, id}}}}}} <-
           fields,
         do: {:shows, at, id}
  end

  defp seen(packet, _body), do: packet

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
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(ctx.at),
      Wire.varint(2),
      <<0.5::float-32, 0.5::float-32, 0.0::float-32, 0, 0>>,
      Wire.varint(1)
    ])

    pig = EntityTypes.id("minecraft:pig")
    for c <- [client, watcher], do: told(c, [{:shows, at, "minecraft:pig"}, {:spawned, pig}])
    assert TestPlayer.state(pid).inventory.slots[36].count == 1
  end
end
