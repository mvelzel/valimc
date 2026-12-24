defmodule Valimc.CrammingTest do
  @moduledoc """
  Too many in one place hurt each other (`LivingEntity.pushEntities`,
  VMC-097i): 24 others that ride nothing, mobs, players, boats and minecarts,
  unless `max_entity_cramming` says otherwise.
  """
  # The game rule is the server's.
  use ExUnit.Case, async: false
  alias Valimc.Entity.{Body, Store}
  alias Valimc.{TestBlocks, TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.{GameRules, Region}

  setup do
    on_exit(fn -> GameRules.set(:max_entity_cramming, 24) end)
  end

  # Walls around the cell `{x, 64, z}`, on stone.
  defp pit({x, z}) do
    stone = Valimc.Data.Blocks.default_state("stone")

    for dx <- -1..1, dz <- -1..1, y <- 63..66, y == 63 or {dx, dz} != {0, 0} do
      TestBlocks.set({x + dx, y, z + dz}, stone)
    end
  end

  defp fill(owner, {x, z}, type, ids) do
    {:ok, body} = Body.new("minecraft:" <> type)

    records =
      for id <- ids, do: Store.body_record(body, <<id::128>>, {x + 0.5, 64.0, z + 0.5})

    :ok = Region.drop_items(owner, records)
  end

  defp cows(owner) do
    entries = Map.values(Valimc.TestRegion.section(owner).entities.store.entries)

    for %{body: %{type: "minecraft:cow"}} = entry <- entries,
        do: Valimc.TestBodies.body(entry).mob.living.health.value
  end

  defp hurt(owner), do: Enum.count(cows(owner), &(&1 < 10.0))

  describe "mobs" do
    setup do
      nonce = System.unique_integer([:positive])
      key = {72_000 + rem(nonce, 333) * 3, 2920}
      base = Path.join(System.tmp_dir!(), "valimc-cramming-#{nonce}")

      TestScope.isolate([key],
        world_path: base,
        item_simulation: true,
        region_ticks: :manual,
        regionizer: false
      )

      File.mkdir_p!(base)
      Valimc.TestDisk.write(base, key, :items, %{records: []})
      {:ok, {pid, _} = owner} = TestWorld.item_owner(key)

      on_exit(fn ->
        for {pid, _} <- TestWorld.registered(key), do: TestScope.kill(pid)
        File.rm_rf(base)
      end)

      at = {elem(key, 0) * 128 + 8, elem(key, 1) * 128 + 8}
      pit(at)
      TestScope.simulate(pid, key)
      %{owner: owner, at: at}
    end

    test "25 cows in a cell die until 24 are left", ctx do
      fill(ctx.owner, ctx.at, "cow", 1..24)
      {:ok, _} = Region.step(ctx.owner, 60)
      assert hurt(ctx.owner) == 0
      fill(ctx.owner, ctx.at, "cow", 25..28)
      {:ok, _} = Region.step(ctx.owner, 20)
      assert hurt(ctx.owner) > 0
      {:ok, _} = Region.step(ctx.owner, 200)
      left = cows(ctx.owner)
      assert length(left) in 1..24
      {:ok, _} = Region.step(ctx.owner, 60)
      assert cows(ctx.owner) == left
    end

    test "minecarts crowd too, and the rule may allow any", ctx do
      GameRules.set(:max_entity_cramming, 0)
      fill(ctx.owner, ctx.at, "cow", 1..20)
      fill(ctx.owner, ctx.at, "minecart", 21..28)
      {:ok, _} = Region.step(ctx.owner, 40)
      assert hurt(ctx.owner) == 0
      GameRules.set(:max_entity_cramming, 24)
      {:ok, _} = Region.step(ctx.owner, 40)
      assert hurt(ctx.owner) > 0
    end
  end

  @tag :tcp
  test "a player among 24 cows is hurt, and its death says why" do
    ctx = TestPlayer.scope("Crammed", {52_600, 990}, cleanup_radius: 2, survival: {2, false})
    TestScope.isolate(TestScope.neighborhood(ctx.key, 2), item_simulation: true)
    {rx, rz} = ctx.key
    at = {x, z} = {rx * 128 + 40, rz * 128 + 40}

    pose =
      Map.merge(ctx.pose, %{
        x: x + 0.5,
        y: 64.0,
        z: z + 0.5,
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

    pit(at)
    TestPlayer.save(ctx, pose, Valimc.Menus.Inventory.new())
    {_client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = TestWorld.owner(ctx.key)
    fill(owner, at, "cow", 1..24)

    TestWait.until(fn ->
      TestPlayer.tick(pid)
      TestPlayer.living(pid).health.value < 20.0
    end)

    assert TestPlayer.living(pid).health.last_hurt == 6.0
  end
end
