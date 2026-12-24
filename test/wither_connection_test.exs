defmodule Valimc.WitherConnectionTest do
  @moduledoc """
  A wither and a player, over a connection (VMC-045b2a): its boss bar comes
  with it, follows its health and goes with it; its skull withers and kills
  the player, whose death heals it and leaves a rose; a player builds one
  (VMC-045b2b).
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Data.{Blocks, EffectTypes}
  alias Valimc.Entity.{Body, Projectile, Store}
  alias Valimc.Living.DamageSource
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, Food, GameMode}
  alias Valimc.Player.Advancements.Progress
  alias Valimc.Protocol.{BossPackets, ItemStack, Wire}
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestWait}
  alias Valimc.TestClient, as: Client
  alias Valimc.World.Region

  @wither <<61::128>>
  @name Valimc.Text.translatable("entity.minecraft.wither")

  setup ctx do
    mode = Map.get(ctx, :mode, :survival)
    ctx = TestPlayer.scope("Wither", {149_000, 991}, survival: {2, false})
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    TestPlayer.tick_rate(200)

    player = %{
      x: ctx.pose.x,
      y: 64.0,
      z: ctx.pose.z,
      yaw: 0.0,
      pitch: 0.0,
      game_mode: GameMode.new(mode),
      abilities: Abilities.for_mode(mode),
      motion: %Valimc.Player.Motion{on_ground: true},
      living: %Valimc.Living{},
      last_death: nil,
      food: %Food{}
    }

    TestPlayer.save(ctx, player, %Inventory{})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    Map.merge(ctx, %{client: client, pid: pid, owner: owner})
  end

  defp entry(ctx) do
    store = Valimc.TestRegion.section(ctx.owner).entities.store
    with {:ok, {_, id, _}} <- Store.find(store, @wither), do: store.entries[id], else: (_ -> nil)
  end

  defp health(ctx), do: Store.record(entry(ctx)).mob.living.health.value

  defp summon(ctx, dz, change) do
    {:ok, body} = Body.spawned("minecraft:wither", :command)
    at = {ctx.pose.x, 64.0, ctx.pose.z + dz}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(change.(body), @wither, at)])
    TestWait.until(fn -> entry(ctx) end)
  end

  defp hurt(ctx, amount) do
    hit = %{source: DamageSource.new(:mob_attack), amount: amount, attacker: nil}
    {:ok, %{hurt: true}} = Region.hurt_entity(ctx.owner, @wither, hit)
  end

  defp packet({_, payload}), do: IO.iodata_to_binary(payload)

  @tag mode: :creative
  test "its bar comes with it, follows its health and goes with it", ctx do
    summon(ctx, 12, & &1)
    {<<bar::binary-16, _::binary>> = add, client} = Client.await(ctx.client, :play, "boss_event")
    assert add == packet(BossPackets.add(bar, @name, 1.0, 5, 0, 1))

    hurt(ctx, 100.0)

    {<<_::binary-16, 2, progress::float-32>>, client} =
      await_bar(client, &match?(<<_::binary-16, 2, _::binary>>, &1))

    assert progress > 0.6 and progress < 0.75

    :ok = Region.name_entity(ctx.owner, @wither, {:string, "Bob"})
    named = packet(BossPackets.name(bar, {:string, "Bob"}))
    {_, client} = await_bar(client, &(&1 == named))

    {:ok, _} = Region.kill_entities(ctx.owner, [@wither])
    removed = packet(BossPackets.remove(bar))
    await_bar(client, &(&1 == removed))
  end

  # Meanwhile its health changes the bar, and a new owner sends it whole again.
  defp await_bar(client, wanted?) do
    {packet, client} = Client.await(client, :play, "boss_event")
    if wanted?.(packet), do: {packet, client}, else: await_bar(client, wanted?)
  end

  test "its skull withers the player", ctx do
    summon(ctx, 12, &put_in(&1.mob.no_ai, true))
    shoot(ctx)
    withered = EffectTypes.id("wither")
    TestWait.until(fn -> TestPlayer.living(ctx.pid).effects[withered] end)
    assert TestPlayer.living(ctx.pid).health.value <= 12.0
  end

  test "a player its skull kills heals it", ctx do
    summon(ctx, 12, &put_in(&1.mob.no_ai, true))
    hurt(ctx, 100.0)
    before = health(ctx)
    TestConn.replace(ctx.pid, fn s -> put_in(s.player.living.health.value, 5.0) end)
    shoot(ctx)
    {death, _} = Client.await(ctx.client, :play, "player_combat_kill", 3000)
    assert death =~ "death.attack.witherSkull" and death =~ "entity.minecraft.wither"
    TestWait.until(fn -> health(ctx) >= before + 5.0 end)
    # Its rose, which no soil here takes (VMC-045b2b).
    rose = ItemStack.new("wither_rose")

    TestWait.until(fn ->
      store = Valimc.TestRegion.section(ctx.owner).entities.store
      Enum.any?(store.entries, &match?({_, %{kind: :item, stack: ^rose}}, &1))
    end)
  end

  # VMC-045b2b.
  @tag mode: :creative
  test "a player who sets the last skull has summoned one", ctx do
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z) + 3}
    sand = Blocks.default_state("soul_sand")
    skull = Blocks.default_state("wither_skeleton_skull")
    for dx <- -1..1, do: :ok = TestBlocks.set({x + dx, 65, z}, sand)
    :ok = TestBlocks.set({x, 64, z}, sand)
    for dx <- [-1, 1], do: :ok = TestBlocks.set({x + dx, 66, z}, skull)

    TestConn.replace(ctx.pid, fn s ->
      put_in(s.inventory.slots[36], ItemStack.new("wither_skeleton_skull"))
    end)

    Client.send_packet(ctx.client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position({x, 65, z}),
      Wire.varint(1),
      <<0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(1)
    ])

    TestWait.until(fn ->
      TestPlayer.tick(ctx.pid)
      Progress.done?(TestPlayer.state(ctx.pid).advancements, "minecraft:nether/summon_wither")
    end)

    withers = fn ->
      for {_, %{body: %{type: "minecraft:wither"}} = e} <-
            Valimc.TestRegion.section(ctx.owner).entities.store.entries,
          do: e
    end

    TestWait.until(fn -> withers.() != [] end)
    assert [%{entity: e, body: %{data: %{invul: invul}}}] = withers.()
    assert {e.x, e.z} == {x + 0.5, z + 0.5} and invul > 0
  end

  defp shoot(ctx) do
    %{entity: e} = entry(ctx)
    owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: "minecraft:wither"}
    body = Projectile.new("minecraft:wither_skull", owner)
    body = %{body | velocity: {0.0, 0.0, -0.5}}
    at = {ctx.pose.x, 65.0, ctx.pose.z + 5}
    record = Store.body_record(body, :crypto.strong_rand_bytes(16), at)
    :ok = Region.drop_items(ctx.owner, [record])
  end
end
