defmodule Valimc.BoatTest do
  @moduledoc """
  Boats in an owner (VMC-046a1): one floats, carries what lands on it and
  comes back from its log with its chest; hits wear it until it breaks and
  drops its named item and contents; none is placed inside another. Their
  motion is checked against vanilla by `scripts/check_boats.exs`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.Region

  @boat <<1::128>>
  @cow <<3::128>>

  setup do
    nonce = System.unique_integer([:positive])
    key = {116_000 + rem(nonce, 333) * 3, 3300}
    base = Path.join(System.tmp_dir!(), "valimc-boat-#{nonce}")
    TestScope.isolate(key, world_path: base, item_simulation: true, region_ticks: :manual)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(key)
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 40, rz * 128 + 40}

    # A pool two deep in a stone basin.
    cells =
      for x <- (x0 - 5)..(x0 + 5), z <- (z0 - 5)..(z0 + 5), y <- 70..72, into: %{} do
        rim = abs(x - x0) == 5 or abs(z - z0) == 5 or y == 70
        {{x, y, z}, Blocks.default_state(if rim, do: "stone", else: "water")}
      end

    for part <- Enum.chunk_every(cells, 60) do
      {:ok, observed} = Region.observe_blocks(owner, Enum.map(part, &elem(&1, 0)))
      {:ok, _} = Region.set_blocks(owner, observed.fence, Map.new(part))
    end

    :ok = TestScope.simulate(owner, key)
    %{key: key, owner: owner, at: {x0 + 0.5, z0 + 0.5}}
  end

  defp boat(type, position, change \\ & &1) do
    {:ok, body} = Body.new(type)
    Store.body_record(change.(body), @boat, position)
  end

  defp store(owner), do: Valimc.TestRegion.section(owner).entities.store

  defp entry(owner, uuid \\ @boat) do
    current = store(owner)

    case Store.find(current, uuid) do
      {:ok, {_, id, _}} -> current.entries[id]
      _ -> nil
    end
  end

  test "a chest boat floats, carries a cow and comes back from its log with its chest", ctx do
    {x, z} = ctx.at
    items = %{0 => ItemStack.new("diamond", 3), 26 => ItemStack.new("dirt", 64)}
    fill = &put_in(&1.data.items, items)
    :ok = Region.place_vehicle(ctx.owner, boat("minecraft:oak_chest_boat", {x, 73.0, z}, fill))
    {:ok, cow} = Body.new("minecraft:cow")

    # Nothing else fits where it is.
    twin = %{boat("minecraft:oak_boat", {x + 1.0, 73.0, z}) | uuid: <<2::128>>}
    assert {:error, :boat_occupied} = Region.place_vehicle(ctx.owner, twin)
    {:ok, _} = Region.step(ctx.owner, 60)
    floating = entry(ctx.owner)
    assert floating.body.data.status == :in_water
    assert floating.entity.y > 72.0 and floating.entity.y < 73.0

    :ok = Region.drop_items(ctx.owner, [Store.body_record(cow, <<3::128>>, {x, 75.0, z})])
    {:ok, _} = Region.step(ctx.owner, 15)
    top = entry(ctx.owner).entity.y + 0.5625
    assert_in_delta entry(ctx.owner, <<3::128>>).entity.y, top, 0.1

    saved = entry(ctx.owner)
    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    loaded = entry(owner)
    assert loaded.body == %{saved.body | ride: nil} and loaded.body.data.items == items
    assert {loaded.entity.x, loaded.entity.y} == {saved.entity.x, saved.entity.y}
  end

  test "a cow gets into a boat, is found in it after a crash, and out of it when it sinks", ctx do
    {x, z} = ctx.at
    :ok = Region.place_vehicle(ctx.owner, boat("minecraft:oak_boat", {x, 72.5, z}))
    {:ok, cow} = Body.new("minecraft:cow")
    calm = put_in(cow.mob.no_ai, true)
    :ok = Region.drop_items(ctx.owner, [Store.body_record(calm, @cow, {x + 1.0, 72.5, z})])
    {:ok, _} = Region.step(ctx.owner, 5)
    assert [{@cow, _, :mob}] = entry(ctx.owner).body.passengers

    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    :ok = TestScope.simulate(owner, ctx.key)
    {:ok, _} = Region.step(owner, 2)
    assert [{@cow, id, :mob}] = entry(owner).body.passengers
    seat = entry(owner, @cow).entity
    assert seat.entity_id == id
    assert_in_delta seat.y, entry(owner).entity.y + 0.1875, 1.0e-6

    # Under water for sixty ticks, it throws the cow out.
    column =
      for dx <- -2..2, dz <- -2..2, y <- 73..78, into: %{} do
        rim = abs(dx) == 2 or abs(dz) == 2

        {{floor(x) + dx, y, floor(z) + dz},
         Blocks.default_state(if rim, do: "stone", else: "water")}
      end

    for part <- Enum.chunk_every(column, 60) do
      {:ok, observed} = Region.observe_blocks(owner, Enum.map(part, &elem(&1, 0)))
      {:ok, _} = Region.set_blocks(owner, observed.fence, Map.new(part))
    end

    {:ok, _} = Region.step(owner, 40)
    assert [{@cow, _, :mob}] = entry(owner).body.passengers
    {:ok, _} = Region.step(owner, 40)
    assert entry(owner).body.passengers == []
    assert entry(owner, @cow) != nil
  end

  test "hits break a boat, which leaves its named item and its chest's; creative takes it", ctx do
    {x, z} = ctx.at
    name = {:string, "Ferry"}

    fill = fn body ->
      %{put_in(body.data.items, %{4 => ItemStack.new("dirt", 9)}) | custom_name: name}
    end

    hit = %{source: Valimc.Living.DamageSource.new(:player_attack), amount: 3.0}
    :ok = Region.place_vehicle(ctx.owner, boat("minecraft:bamboo_chest_raft", {x, 74.0, z}, fill))
    assert {:ok, %{hurt: true}} = Region.hurt_entity(ctx.owner, @boat, hit)
    assert %{damage: 30.0, hurt: 10, hurt_dir: -1} = entry(ctx.owner).body.data
    {:ok, _} = Region.step(ctx.owner, 5)
    assert %{damage: 25.0, hurt: 5} = entry(ctx.owner).body.data
    {:ok, _} = Region.hurt_entity(ctx.owner, @boat, hit)
    {:ok, _} = Region.step(ctx.owner, 1)
    assert entry(ctx.owner) == nil

    dropped = for {_, %{stack: stack}} <- store(ctx.owner).entries, do: stack

    {[raft], dirt} =
      Enum.split_with(dropped, &(&1.item_id == ItemStack.new("bamboo_chest_raft").item_id))

    assert raft.components["minecraft:custom_name"] == name
    assert Enum.sum_by(dirt, & &1.count) == 9

    creative =
      Map.put(hit, :attacker, %{creative: true, type: "minecraft:player", uuid: <<9::128>>})

    :ok = Region.place_vehicle(ctx.owner, boat("minecraft:oak_boat", {x, 78.0, z}))
    {:ok, _} = Region.hurt_entity(ctx.owner, @boat, creative)
    {:ok, _} = Region.step(ctx.owner, 1)
    assert entry(ctx.owner) == nil
    after_hit = for {_, %{stack: stack}} <- store(ctx.owner).entries, do: stack
    assert Enum.count(after_hit, &(&1.item_id == ItemStack.new("oak_boat").item_id)) == 0
  end

  defp count(stacks), do: Enum.sum_by(Enum.reject(stacks, &is_nil/1), & &1.count)

  defp dropped(owner), do: count(for {_, %{stack: stack}} <- store(owner).entries, do: stack)

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp slots(owner, position),
    do: Tuple.to_list(Valimc.TestRegion.section(owner).containers.entries[position].slots)

  test "hoppers and droppers reach a chest boat, and its loot rolls once", ctx do
    x = floor(elem(ctx.at, 0))
    z = floor(elem(ctx.at, 1))
    {below, beside, dropper, power} = {{x, 80, z}, {x + 2, 81, z}, {x - 2, 81, z}, {x - 2, 82, z}}
    table = "minecraft:chests/simple_dungeon"
    at = {x + 0.5, 81.0, z + 0.5}
    {:ok, loot, _} = Valimc.Blocks.Loot.fill(table, 5, {x * 1.0, 80.5, z * 1.0}, size: 27)
    loot = count(Tuple.to_list(loot))
    assert loot > 1

    set(ctx.owner, %{
      below => Blocks.state("hopper", %{"facing" => "down", "enabled" => "true"}),
      beside => Blocks.state("hopper", %{"facing" => "west", "enabled" => "true"}),
      dropper => Blocks.state("dropper", %{"facing" => "east", "triggered" => "false"})
    })

    # One more in the hopper beside it and in the dropper.
    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      containers =
        for position <- [beside, dropper], reduce: section.containers do
          containers ->
            {:ok, entry} = Valimc.World.Containers.observe(containers, position)
            slots = put_elem(entry.slots, 0, ItemStack.new("dirt"))

            {:ok, next, _} =
              Valimc.World.Containers.replace(containers, position, entry.revision, slots)

            next
        end

      %{section | containers: containers}
    end)

    fill = &%{&1 | data: %{&1.data | loot_table: table, loot_seed: 5}}
    :ok = Region.place_vehicle(ctx.owner, boat("minecraft:oak_chest_boat", at, fill))
    set(ctx.owner, %{power => Blocks.default_state("redstone_block")})
    {:ok, _} = Region.step(ctx.owner, 6)

    aboard = entry(ctx.owner).body.data
    assert aboard.loot_table == nil
    assert count(slots(ctx.owner, beside)) == 0 and count(slots(ctx.owner, dropper)) == 0
    assert count(slots(ctx.owner, below)) == 1
    assert count(Map.values(aboard.items)) == loot + 1
    assert dropped(ctx.owner) == 0

    # Killed it leaves what it holds, and one never opened what its table gives.
    assert {:ok, 1} = Region.kill_entities(ctx.owner, [@boat])
    assert dropped(ctx.owner) == loot + 1

    :ok =
      Region.place_vehicle(
        ctx.owner,
        boat("minecraft:oak_chest_boat", {x + 0.5, 90.0, z + 0.5}, fill)
      )

    assert {:ok, 1} = Region.kill_entities(ctx.owner, [@boat])
    assert dropped(ctx.owner) == 2 * loot + 1
  end

  test "a rider whose seat hangs over the section's border is saved with its boat", ctx do
    {rx, rz} = ctx.key
    at = {rx * 128 + 127.9, 90.0, rz * 128 + 40.5}
    east = {rx + 1, rz}

    TestScope.isolate(east,
      world_path: Valimc.config(:world_path, ctx.key),
      region_ticks: :manual
    )

    {:ok, {pid, _} = neighbour} = Valimc.TestWorld.owner(east)
    on_exit(fn -> TestScope.kill(pid) end)

    for {owner, columns} <- [{ctx.owner, 124..127}, {neighbour, 128..130}] do
      floor = for dx <- columns, dz <- 38..42, do: {rx * 128 + dx, 89, rz * 128 + dz}
      set(owner, Map.new(floor, &{&1, Blocks.default_state("stone")}))
    end

    :ok =
      Region.place_vehicle(ctx.owner, boat("minecraft:oak_chest_boat", at, &%{&1 | yaw: -90.0}))

    {:ok, cow} = Body.new("minecraft:cow")
    calm = put_in(cow.mob.no_ai, true)
    {x, y, z} = at
    :ok = Region.drop_items(ctx.owner, [Store.body_record(calm, @cow, {x - 1.1, y, z})])
    {:ok, _} = Region.step(ctx.owner, 5)
    assert [{@cow, _, :mob}] = entry(ctx.owner).body.passengers
    assert entry(ctx.owner, @cow).entity.x > rx * 128 + 128.0

    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    :ok = TestScope.simulate(owner, ctx.key)
    # It takes its seat at the first tick its section is not writing.
    seated =
      Enum.find_value(1..20, fn _ ->
        {:ok, _} = Region.step(owner, 1)
        with [] <- entry(owner).body.passengers, do: Process.sleep(5) && nil
      end)

    assert [{@cow, _, :mob}] = seated
  end
end
