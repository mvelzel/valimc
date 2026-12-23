defmodule Valimc.SpawnEggConnectionTest do
  @moduledoc """
  A player's spawn eggs through a connection (VMC-043f): on a block, on a
  mob of its type, on a spawner, at water, and picked from a mob. What an egg gives its mob is the vanilla
  stage's (`spawn_eggs`).
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.{ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestPlayer, TestWait}
  alias Valimc.World.{BlockEntities, Region}

  setup do
    ctx = TestPlayer.scope("SpawnEggs", {147_000, 997}, survival: {2, false})
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    ctx
  end

  defp section(owner), do: Valimc.TestRegion.section(owner)

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  # The mobs of `type` as their records.
  defp mobs(owner, type) do
    for {id, %{kind: :mob, native: ref, body: %{type: ^type}}} <-
          section(owner).entities.store.entries,
        [record] = Valimc.Native.mob_section_records(ref, [id]),
        do: {id, record}
  end

  defp select(client, pid, slot) do
    Client.send_packet(client, :play, "set_carried_item", <<slot::16>>)
    TestWait.until(fn -> TestPlayer.state(pid).inventory.selected == slot end)
  end

  defp use_on(client, position, sequence) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(position),
      Wire.varint(1),
      <<0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(sequence)
    ])

    {_, client} = Client.await(client, :play, "block_changed_ack")
    client
  end

  defp count(pid, slot) do
    case TestPlayer.state(pid).inventory.slots[slot] do
      nil -> 0
      stack -> stack.count
    end
  end

  test "eggs make mobs, babies and spawner mobs, use up in survival, and come from a pick", ctx do
    player =
      Map.merge(ctx.pose, %{
        y: 64.0,
        yaw: 0.0,
        pitch: 0.0,
        living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
        game_mode: GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival),
        motion: %Valimc.Player.Motion{},
        last_death: nil,
        food: %Valimc.Player.Food{}
      })

    named = %ItemStack{
      ItemStack.new("cow_spawn_egg", 3)
      | components: %{
          "minecraft:custom_name" => {:string, "Bessie"},
          "minecraft:entity_data" => %{
            "id" => "minecraft:cow",
            "data" => {:compound, %{"NoAI" => {:byte, 1}, "Health" => NBT.float(3.0)}}
          }
        }
    }

    slots = %{
      36 => named,
      37 => ItemStack.new("blaze_spawn_egg", 2),
      38 => ItemStack.new("salmon_spawn_egg", 2)
    }

    {bx, bz} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    ground = {bx + 2, 64, bz}
    spawner = {bx, 64, bz + 2}
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    set(owner, %{ground => Blocks.default_state("oak_slab")})
    {:ok, nbt} = BlockEntities.encode_nbt({:compound, Valimc.Blocks.Spawner.new("minecraft:pig")})
    kind = Valimc.Blocks.BlockEntityTypes.type_named("minecraft:mob_spawner")
    token = make_ref()
    entries = %{spawner => {kind, nbt}}
    edits = %{spawner => Blocks.default_state("spawner")}
    :ok = Region.prepare_box(owner, token, edits, %{}, entries)
    {:ok, _} = Region.commit_box(owner, token, entries)

    TestPlayer.save(ctx, player, %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)

    # On a slab: the mob stands on it, named, finishes its spawn and then
    # takes the egg's entity data.
    client = use_on(client, ground, 1)
    assert count(pid, 36) == 2
    TestWait.until(fn -> match?([{_, %{mob: %{no_ai: true}}}], mobs(owner, "minecraft:cow")) end)
    [{cow, record}] = mobs(owner, "minecraft:cow")
    assert {record.x, record.y, record.z} == {bx + 2.5, 64.5, bz + 0.5}
    assert record.custom_name == {:string, "Bessie"}
    assert record.mob.living.health.value == 3.0
    assert record.data.sound_variant != nil and not Map.has_key?(record.mob, :patch)

    # On the cow: its baby, without the entity data.
    Client.send_packet(client, :play, "interact", [Wire.varint(cow), Wire.varint(0), <<0, 0>>])
    TestWait.until(fn -> length(mobs(owner, "minecraft:cow")) == 2 end)
    TestWait.until(fn -> count(pid, 36) == 1 end)
    [baby] = for {id, r} <- mobs(owner, "minecraft:cow"), id != cow, do: r
    assert baby.data.age < 0 and baby.custom_name == {:string, "Bessie"}
    refute Map.get(baby.mob, :no_ai, false)

    # Another type's egg makes no baby; the blaze goes into the spawner.
    select(client, pid, 1)
    client = use_on(client, spawner, 2)
    assert count(pid, 37) == 1

    spawns = fn ->
      block = Blocks.default_state("spawner")
      %{nbt: nbt} = BlockEntities.live(section(owner).block_entities, spawner, block)
      {:ok, {:compound, fields}} = NBT.read(nbt)
      fields
    end

    assert {:compound, %{"entity" => {:compound, %{"id" => {:string, "minecraft:blaze"}}}}} =
             spawns.()["SpawnData"]

    assert spawns.()["Delay"] == {:short, 20}
    assert mobs(owner, "minecraft:blaze") == []

    # At water, from above the source.
    water = {bx, 63, bz + 1}
    set(owner, %{water => Blocks.default_state("water")})
    select(client, pid, 2)

    Client.send_packet(client, :play, "use_item", [
      Wire.varint(0),
      Wire.varint(3),
      <<0.0::float-32, 60.0::float-32>>
    ])

    TestWait.until(fn -> length(mobs(owner, "minecraft:salmon")) == 1 end)
    TestWait.until(fn -> count(pid, 38) == 1 end)

    # A pick finds the egg held elsewhere; in creative one not held is new.
    pick = fn id ->
      Client.send_packet(client, :play, "pick_item_from_entity", [Wire.varint(id), <<0>>])
    end

    [{salmon, _}] = mobs(owner, "minecraft:salmon")
    select(client, pid, 5)
    pick.(salmon)
    TestWait.until(fn -> TestPlayer.state(pid).inventory.selected == 2 end)

    Valimc.TestConn.replace(pid, fn s ->
      %{
        s
        | player: %{s.player | game_mode: GameMode.new(:creative)},
          inventory: %{s.inventory | infinite_materials: true}
      }
    end)

    pick.(cow)
    TestWait.until(fn -> TestPlayer.state(pid).inventory.selected == 3 end)

    assert TestPlayer.state(pid).inventory.slots[39] == ItemStack.new("cow_spawn_egg")
    assert ItemTypes.item(TestPlayer.state(pid).inventory.slots[39].item_id)["name"] =~ "cow"

    # Creative uses none up.
    use_on(client, ground, 4)
    TestWait.until(fn -> length(mobs(owner, "minecraft:cow")) == 3 end)
    assert count(pid, 39) == 1
  end
end
