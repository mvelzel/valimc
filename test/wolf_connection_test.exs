defmodule Valimc.WolfConnectionTest do
  @moduledoc """
  A player and its wolves through a connection (VMC-043g): a bone tames one,
  it joins what its owner fights, two of them have a tame pup, and their
  owner alone reads how one died. How a wolf behaves is the vanilla stages'
  (`wolves`, `animals`).
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Entity.{Body, EntityTag, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestPlayer, TestWait}
  alias Valimc.World.Region

  setup do
    ctx = TestPlayer.scope("Wolves", {151_000, 997}, survival: {2, false})
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    ctx
  end

  # The live mobs of `type`: `{id, record}`.
  defp mobs(owner, type) do
    for {id, %{kind: :mob, native: ref, body: %{type: ^type}}} <-
          Valimc.TestRegion.section(owner).entities.store.entries,
        [record] = Valimc.Native.mob_section_records(ref, [id]),
        do: {id, record}
  end

  defp put(owner, type, uuid, position, data) do
    {:ok, body} = Body.new(type)
    {patch, left} = EntityTag.read(type, data)
    true = left == %{}

    :ok =
      Region.drop_items(owner, [Store.body_record(EntityTag.apply(body, patch), uuid, position)])
  end

  defp chat(client, words) do
    {body, client} = Client.await(client, :play, "system_chat", 3000)
    if Enum.all?(words, &String.contains?(body, &1)), do: client, else: chat(client, words)
  end

  test "a bone tames, the pack fights for its owner, breeds tame and is mourned", ctx do
    %{x: x, z: z} = ctx.pose
    uuid = ctx.uuid

    player = %{
      living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
      x: x,
      y: 64.0,
      z: z,
      yaw: -90.0,
      pitch: 0.0,
      game_mode: GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      last_death: nil,
      food: %Valimc.Player.Food{}
    }

    TestPlayer.save(ctx, player, %Inventory{
      slots: %{36 => %{ItemStack.new("bone") | count: 64}}
    })

    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    # One that stands still, until a bone tames it.
    put(owner, "minecraft:wolf", <<1::128>>, {x + 2.0, 64.0, z}, %{"NoAI" => {:byte, 1}})
    {_, client} = Client.await(client, :play, "add_entity")
    [{wolf, _}] = mobs(owner, "minecraft:wolf")

    TestWait.until(fn ->
      Client.send_packet(client, :play, "interact", [Wire.varint(wolf), Wire.varint(0), <<0, 0>>])
      Process.sleep(30)
      match?([{_, %{data: %{tame: true}}}], mobs(owner, "minecraft:wolf"))
    end)

    [{_, record}] = mobs(owner, "minecraft:wolf")
    assert %{owner: ^uuid, ordered: true} = record.data
    assert record.mob.living.health.value == 40.0
    assert TestPlayer.state(pid).inventory.slots[36].count < 64

    # What its owner's sweeps and smashes spare.
    row = Valimc.TestRegion.section(owner).entities.store.entries[wolf].body
    assert Valimc.World.Scoreboard.Allies.allied?(uuid, <<1::128>>, row)
    refute Valimc.World.Scoreboard.Allies.allied?(<<8::128>>, <<1::128>>, row)

    # Two that love one another have a pup of the same owner.
    for n <- 2..3 do
      put(owner, "minecraft:wolf", <<n::128>>, {x + 3.0, 64.0, z + n}, %{
        "Owner" => {:int_array, uuid},
        "Health" => Valimc.Data.NBT.float(20.0),
        "InLove" => {:int, 600}
      })
    end

    pup =
      TestWait.until(fn ->
        Enum.find_value(mobs(owner, "minecraft:wolf"), fn {_, r} -> r.data.age < 0 && r end)
      end)

    assert %{owner: ^uuid, tame: true, ordered: false} = pup.data
    assert pup.mob.attributes["minecraft:max_health"].base == 40.0

    # The owner's blow on a pig: its wolves finish it.
    put(owner, "minecraft:pig", <<9::128>>, {x + 2.0, 64.0, z - 1.0}, %{"NoAI" => {:byte, 1}})

    [{pig, _}] =
      TestWait.until(fn ->
        found = mobs(owner, "minecraft:pig")
        found != [] && found
      end)

    Client.send_packet(client, :play, "attack", Wire.varint(pig))
    TestWait.until(fn -> mobs(owner, "minecraft:pig") == [] end)

    {:ok, _} =
      Region.hurt_entity(owner, <<1::128>>, %{
        source: Valimc.Living.DamageSource.new(:lava),
        amount: 400.0
      })

    chat(client, ["death.attack.lava", "entity.minecraft.wolf"])
  end
end
