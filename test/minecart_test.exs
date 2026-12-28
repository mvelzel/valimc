defmodule Valimc.MinecartTest do
  @moduledoc """
  Minecarts in an owner (VMC-046b2, VMC-046b3): one a dispenser puts on powered rails
  takes a cow in, crosses into the next section, is felt by a detector rail
  and throws its cow out on an activator rail; a comparator reads a chest
  minecart; a furnace minecart burns its coal and pushes; a fall hurts who
  rides; broken ones drop; a hopper minecart gathers what lies above and beside it;
  a TNT minecart spares the rails; a command block minecart runs its command.
  Their motion is checked against vanilla by `scripts/check_minecarts.exs`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Rails
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Cart, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.Region

  @cart <<1::128>>
  @other <<2::128>>
  @cow <<3::128>>
  @y 70

  setup do
    nonce = System.unique_integer([:positive])
    key = {117_000 + rem(nonce, 333) * 3, 3400}
    base = Path.join(System.tmp_dir!(), "valimc-minecart-#{nonce}")
    TestScope.isolate(key, world_path: base, item_simulation: true, region_ticks: :manual)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(key)
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 40, rz * 128 + 40}
    :ok = TestScope.simulate(owner, key)
    %{key: key, owner: owner, x: x0, z: z0}
  end

  defp set(owner, edits) do
    for part <- Enum.chunk_every(edits, 60) do
      {:ok, observed} = Region.observe_blocks(owner, Enum.map(part, &elem(&1, 0)))
      {:ok, _} = Region.set_blocks(owner, observed.fence, Map.new(part))
    end
  end

  # Rails from `x + from` to `x + to` on stone: `special` gives the ones that
  # are not plain.
  defp track(ctx, from, to, special \\ %{}) do
    cells = for dx <- from..to, dz <- -1..1, do: {{ctx.x + dx, @y - 1, ctx.z + dz}, stone()}
    set(ctx.owner, cells)

    set(
      ctx.owner,
      for dx <- from..to do
        {{ctx.x + dx, @y, ctx.z},
         Map.get(special, dx, Blocks.state("rail", %{"shape" => "east_west"}))}
      end
    )
  end

  defp stone, do: Blocks.default_state("stone")

  defp rail(name),
    do: Blocks.state(name, %{"shape" => "east_west", "powered" => "false"})

  defp put(ctx, type, dx, change \\ & &1, uuid \\ @cart) do
    {:ok, body} = Body.new(type)
    at = {ctx.x + dx + 0.5, @y + 0.0625, ctx.z + 0.5}
    :ok = Region.place_vehicle(ctx.owner, Store.body_record(change.(body), uuid, at))
  end

  defp cow(ctx, dx, uuid \\ @cow) do
    {:ok, cow} = Body.new("minecraft:cow")
    calm = put_in(cow.mob.no_ai, true)
    at = {ctx.x + dx + 0.5, @y + 0.0625, ctx.z + 0.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(calm, uuid, at)])
  end

  defp store(owner), do: Valimc.TestRegion.section(owner).entities.store

  defp entry(owner, uuid \\ @cart) do
    current = store(owner)

    case Store.find(current, uuid) do
      {:ok, {_, id, _}} -> current.entries[id]
      _ -> nil
    end
  end

  defp block(owner, position) do
    {:ok, observed} = Region.observe_blocks(owner, [position])
    observed.blocks[position]
  end

  defp powered?(owner, position),
    do: Map.new(Blocks.properties(block(owner, position)))["powered"] == "true"

  defp step(ctx, ticks), do: {:ok, _} = Region.step(ctx.owner, ticks)

  defp until(ctx, ticks, test) do
    Enum.find(1..ticks, fn _ ->
      step(ctx, 1)
      test.()
    end) || flunk("nothing in #{ticks} ticks")
  end

  defp dropped(owner) do
    for {_, %{stack: stack}} <- store(owner).entries,
        reduce: %{},
        do: (acc -> Map.update(acc, stack.item_id, stack.count, &(&1 + stack.count)))
  end

  # What the cow rides, and its health as clients see it.
  defp riding(owner), do: elem(Body.riding(entry(owner, @cow).body), 1)

  defp health(owner) do
    {values, _, _, _, _, _} = entry(owner, @cow).body.shown
    for({:health, health, _} <- values, do: health) |> hd()
  end

  defp item(name), do: ItemStack.new(name).item_id

  test "a dispensed minecart takes a cow over a detector rail to an activator rail", ctx do
    track(ctx, -2, 14, %{5 => rail("detector_rail"), 9 => rail("activator_rail")})
    dispenser = {ctx.x - 3, @y, ctx.z}
    facing = %{"facing" => "east", "triggered" => "false"}
    set(ctx.owner, [{dispenser, Blocks.state("dispenser", facing)}])

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:ok, held} = Valimc.World.Containers.observe(section.containers, dispenser)
      slots = put_elem(held.slots, 0, ItemStack.new("minecart"))

      {:ok, next, _} =
        Valimc.World.Containers.replace(section.containers, dispenser, held.revision, slots)

      %{section | containers: next}
    end)

    set(ctx.owner, [{{ctx.x - 3, @y + 1, ctx.z}, Blocks.default_state("redstone_block")}])
    step(ctx, 6)

    assert [{id, %{entity: e, body: %{type: "minecraft:minecart"}}}] =
             Enum.filter(store(ctx.owner).entries, &match?({_, %{body: %Body{}}}, &1))

    assert_in_delta e.x, ctx.x - 1.5, 0.15
    assert dropped(ctx.owner) == %{}

    # The way it is pushed, over a powered activator rail at the end.
    set(ctx.owner, [{{ctx.x + 9, @y - 1, ctx.z}, Blocks.default_state("redstone_block")}])
    cow(ctx, 0)
    entity = store(ctx.owner).entries[id].entity

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      put_in(section.entities.store.entries[id].body.velocity, {0.4, 0.0, 0.0})
    end)

    until(ctx, 20, fn -> store(ctx.owner).entries[id].body.passengers != [] end)
    assert [{@cow, _, :mob}] = store(ctx.owner).entries[id].body.passengers
    assert entity.uuid == store(ctx.owner).entries[id].entity.uuid
    detector = {ctx.x + 5, @y, ctx.z}
    refute powered?(ctx.owner, detector)
    until(ctx, 40, fn -> powered?(ctx.owner, detector) end)
    until(ctx, 60, fn -> store(ctx.owner).entries[id].body.passengers == [] end)
    assert store(ctx.owner).entries[id].body.data.damage > 40.0
    assert riding(ctx.owner) == nil
    until(ctx, 40, fn -> not powered?(ctx.owner, detector) end)
  end

  test "a minecart takes a boat with its cow, through a crash, to an activator rail", ctx do
    track(ctx, -2, 16, %{12 => rail("activator_rail")})
    set(ctx.owner, [{{ctx.x + 12, @y - 1, ctx.z}, Blocks.default_state("redstone_block")}])
    put(ctx, "minecraft:oak_boat", 3, &%{&1 | yaw: 30.0}, @other)
    cow(ctx, 3)
    until(ctx, 10, fn -> match?([{@cow, _, :mob}], entry(ctx.owner, @other).body.passengers) end)
    # A tick ends within its reach; one that ends further off runs it into the boat.
    put(ctx, "minecraft:minecart", 0, &%{&1 | velocity: {0.38, 0.0, 0.0}})

    # The boat is in the minecart, the cow in the boat.
    aboard = fn owner ->
      assert [{@other, boat, :boat}] = entry(owner).body.passengers
      assert {[cow], cart} = Body.riding(entry(owner, @other).body)
      assert cart == entry(owner).entity.entity_id
      assert boat == riding(owner)
      assert cow == entry(owner, @cow).entity.entity_id
      {cart, boat} = {entry(owner).entity, entry(owner, @other).entity}
      assert {boat.x, boat.z} == {cart.x, cart.z}
      assert_in_delta boat.y, cart.y + 0.1875, 1.0e-6
      assert_in_delta entry(owner, @cow).entity.y, boat.y + 0.1875, 1.0e-6
      cart.x
    end

    until(ctx, 30, fn -> entry(ctx.owner).body.passengers != [] end)
    from = aboard.(ctx.owner)
    step(ctx, 5)
    assert aboard.(ctx.owner) > from + 0.5
    assert entry(ctx.owner, @other).body.yaw == 30.0

    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    :ok = TestScope.simulate(owner, ctx.key)
    ctx = %{ctx | owner: owner}
    step(ctx, 2)
    aboard.(owner)

    # Thrown out, it stays there with its cow, and no minecart takes it for a while.
    until(ctx, 80, fn -> entry(owner).body.passengers == [] end)
    assert {[_], nil} = Body.riding(entry(owner, @other).body)
    out = entry(owner, @other).entity
    assert_in_delta out.x, ctx.x + 12.5, 0.6
    step(ctx, 20)
    assert entry(owner).body.passengers == []
    assert riding(owner) == out.entity_id

    # `/ride` puts it in again at once, and a minecart that breaks leaves it.
    :ok = Region.ride(owner, @cart, {:mount, @other})
    step(ctx, 1)
    aboard.(owner)
    {:ok, _} = Region.hurt_entity(owner, @cart, %{source: :player_attack, amount: 5.0})
    step(ctx, 1)
    assert entry(owner) == nil
    assert {[_], nil} = Body.riding(entry(owner, @other).body)
  end

  test "a comparator reads the chest minecart on a detector rail, which comes back from its log",
       ctx do
    track(ctx, -2, 2, %{0 => rail("detector_rail")})
    items = for slot <- 0..13, into: %{}, do: {slot, ItemStack.new("stone", 64)}
    comparator = {ctx.x, @y, ctx.z + 1}
    facing = %{"facing" => "north", "mode" => "compare", "powered" => "false"}
    set(ctx.owner, [{comparator, Blocks.state("comparator", facing)}])
    put(ctx, "minecraft:chest_minecart", 0, &put_in(&1.data.items, items))
    step(ctx, 6)
    assert powered?(ctx.owner, {ctx.x, @y, ctx.z}) and powered?(ctx.owner, comparator)

    saved = entry(ctx.owner)
    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    assert entry(owner).body == saved.body and entry(owner).body.data.items == items

    # Killed it leaves itself and what it holds.
    :ok = TestScope.simulate(owner, ctx.key)
    assert {:ok, 1} = Region.kill_entities(owner, [@cart])
    assert dropped(owner)[item("stone")] == 14 * 64
    {:ok, _} = Region.step(owner, 30)
    refute powered?(owner, {ctx.x, @y, ctx.z})
  end

  test "a comparator that reads a loot minecart opens it", ctx do
    track(ctx, -2, 4, %{0 => rail("detector_rail"), 3 => rail("detector_rail")})
    facing = %{"facing" => "north", "mode" => "compare", "powered" => "false"}
    comparator = {ctx.x, @y, ctx.z + 1}
    set(ctx.owner, [{comparator, Blocks.state("comparator", facing)}])
    fill = &%{&1 | data: %{&1.data | loot_table: "minecraft:chests/simple_dungeon", loot_seed: 5}}
    put(ctx, "minecraft:chest_minecart", 0, fill)
    put(ctx, "minecraft:chest_minecart", 3, fill, @other)
    step(ctx, 25)

    assert %{loot_table: nil, items: items} = entry(ctx.owner).body.data
    assert map_size(items) > 0 and powered?(ctx.owner, comparator)
    # Nobody reads the other.
    assert %{loot_seed: 5, items: none} = entry(ctx.owner, @other).body.data
    assert none == %{} and powered?(ctx.owner, {ctx.x + 3, @y, ctx.z})
  end

  # The section east of this one, in the same group: its owner and where it begins.
  defp east(%{key: {rx, rz}} = ctx) do
    east = {rx + 1, rz}

    TestScope.isolate(east,
      world_path: Valimc.config(:world_path, ctx.key),
      item_simulation: true,
      region_ticks: :manual
    )

    {:ok, {other, _}} = Valimc.TestWorld.owner(east)
    on_exit(fn -> TestScope.kill(other) end)
    # The regionizer may join them first, and the group left without sections stop.
    try do
      {:ok, _} = Region.hand_over(other, elem(ctx.owner, 0))
    catch
      :exit, {reason, _} when reason in [:noproc, :normal] -> :ok
    end

    Valimc.TestWait.until(fn ->
      match?({pid, _, _} when pid == elem(ctx.owner, 0), Valimc.TestWorld.lookup(east))
    end)

    {:ok, beyond} = Valimc.TestWorld.owner(east)
    :ok = TestScope.simulate(beyond, east)
    {beyond, (rx + 1) * 128}
  end

  test "a detector rail over the section's border feels a minecart at once", ctx do
    {beyond, border} = east(ctx)
    rail = {border, @y, ctx.z}

    for {owner, xs} <- [{ctx.owner, (border - 3)..(border - 1)}, {beyond, border..(border + 2)}] do
      set(owner, for(x <- xs, do: {{x, @y - 1, ctx.z}, stone()}))
    end

    set(beyond, [{rail, rail("detector_rail")}])
    step(ctx, 2)
    refute powered?(beyond, rail)

    # Its middle lies in the west, its front on the rail.
    {:ok, body} = Body.new("minecraft:minecart")
    at = {border - 0.25, @y * 1.0, ctx.z + 0.5}
    :ok = Region.place_vehicle(ctx.owner, Store.body_record(body, @cart, at))
    step(ctx, 2)
    assert powered?(beyond, rail)
  end

  test "an armour stand and a minecart it stands in push each other", ctx do
    track(ctx, -3, 6)
    {:ok, stand} = Body.new("minecraft:armor_stand")
    {x, z} = {ctx.x + 0.5, ctx.z + 0.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(stand, @cow, {x + 0.2, @y * 1.0, z})])
    put(ctx, "minecraft:minecart", 0)
    step(ctx, 10)
    assert entry(ctx.owner).entity.x < x - 0.05
    assert entry(ctx.owner, @cow).entity.x > x + 0.2
  end

  test "a resting minecart feels an armour stand that comes to stand in it", ctx do
    track(ctx, -3, 6)
    put(ctx, "minecraft:minecart", 0)
    until(ctx, 40, fn -> Valimc.TestRegion.section(ctx.owner).resting_carts != %{} end)
    step(ctx, 5)
    {:ok, stand} = Body.new("minecraft:armor_stand")
    {x, z} = {ctx.x + 0.5, ctx.z + 0.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(stand, @cow, {x + 0.2, @y * 1.0, z})])
    step(ctx, 10)
    assert entry(ctx.owner).entity.x < x - 0.05
  end

  test "a minecart rests beside a border until something comes near beyond it", ctx do
    {beyond, border} = east(ctx)

    for {owner, xs} <- [{ctx.owner, (border - 6)..(border - 1)}, {beyond, border..(border + 6)}],
        {y, state} <- [{@y - 1, stone()}, {@y, Blocks.state("rail", %{"shape" => "east_west"})}] do
      set(owner, for(x <- xs, do: {{x, y, ctx.z}, state}))
    end

    {:ok, body} = Body.new("minecraft:minecart")
    at = {border - 0.25, @y * 1.0, ctx.z + 0.5}
    :ok = Region.place_vehicle(ctx.owner, Store.body_record(body, @cart, at))
    until(ctx, 40, fn -> Valimc.TestRegion.section(ctx.owner).resting_carts != %{} end)
    step(ctx, 5)
    before = entry(ctx.owner).entity.x
    {:ok, stand} = Body.new("minecraft:armor_stand")
    # A stand pushes what is within 0.45 blocks of it.
    at = {border + 0.1, @y * 1.0, ctx.z + 0.5}
    :ok = Region.drop_items(beyond, [Store.body_record(stand, @cow, at)])
    step(ctx, 10)
    assert entry(ctx.owner).entity.x < before - 0.05
  end

  test "a resting minecart keeps its detector rail pressed, and presses one put under it", ctx do
    track(ctx, -2, 4, %{0 => rail("detector_rail")})
    put(ctx, "minecraft:minecart", 0)
    here = {ctx.x, @y, ctx.z}
    resting = fn -> Valimc.TestRegion.section(ctx.owner).resting_carts != %{} end
    until(ctx, 60, fn -> powered?(ctx.owner, here) and resting.() end)

    # The rail asks every 20 ticks who is on it.
    for _ <- 1..50 do
      step(ctx, 1)
      assert powered?(ctx.owner, here)
    end

    assert resting.()
    set(ctx.owner, [{here, Blocks.state("rail", %{"shape" => "east_west"})}])
    until(ctx, 60, resting)
    step(ctx, 3)
    set(ctx.owner, [{here, rail("detector_rail")}])
    until(ctx, 3, fn -> powered?(ctx.owner, here) end)
  end

  test "a resting minecart falls once what it stands on goes", ctx do
    track(ctx, -2, 4)
    put(ctx, "minecraft:chest_minecart", 0)
    until(ctx, 40, fn -> Valimc.TestRegion.section(ctx.owner).resting_carts != %{} end)
    y = entry(ctx.owner).entity.y
    air = Blocks.default_state("air")
    set(ctx.owner, [{{ctx.x, @y, ctx.z}, air}])
    set(ctx.owner, [{{ctx.x, @y - 1, ctx.z}, air}])
    until(ctx, 10, fn -> entry(ctx.owner).entity.y < y end)
  end

  test "a minecart that comes by resting ones still takes a cow", ctx do
    track(ctx, -4, 12, %{8 => rail("activator_rail")})
    set(ctx.owner, [{{ctx.x + 8, @y - 1, ctx.z}, Blocks.default_state("redstone_block")}])
    put(ctx, "minecraft:chest_minecart", -4)
    until(ctx, 40, fn -> Valimc.TestRegion.section(ctx.owner).resting_carts != %{} end)
    # Until its mobs are no longer told of the vehicles that rest.
    step(ctx, 5)
    assert {2, _, _} = Valimc.TestRegion.section(ctx.owner).mounts_known
    # A tick ends within its reach of the cow.
    cow(ctx, 2.4)
    put(ctx, "minecraft:minecart", 1, &%{&1 | velocity: {0.38, 0.0, 0.0}}, @other)
    until(ctx, 30, fn -> riding(ctx.owner) == entry(ctx.owner, @other).entity.entity_id end)
    until(ctx, 60, fn -> riding(ctx.owner) == nil end)
  end

  test "a furnace minecart takes coal, pushes another along and runs out", ctx do
    track(ctx, -4, 30)
    put(ctx, "minecraft:furnace_minecart", 0)
    put(ctx, "minecraft:minecart", 2, & &1, @other)
    from = {ctx.x - 2.0, @y * 1.0, ctx.z + 0.5}
    refused = {:fuel, ItemStack.new("stone"), from}
    assert :refused = Region.ride(ctx.owner, @cart, refused)
    assert :ok = Region.ride(ctx.owner, @cart, {:fuel, ItemStack.new("coal"), from})
    assert %{fuel: 3600, push_x: 2.5} = entry(ctx.owner).body.data
    step(ctx, 40)
    assert entry(ctx.owner).body.data.fuel == 3560
    assert entry(ctx.owner).entity.x > ctx.x + 2.0
    assert entry(ctx.owner, @other).entity.x > entry(ctx.owner).entity.x + 0.9

    id = entry(ctx.owner).entity.entity_id

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      put_in(section.entities.store.entries[id].body.data.fuel, 1)
    end)

    step(ctx, 1)
    assert %{fuel: 0, push_x: +0.0, push_z: +0.0} = entry(ctx.owner).body.data
  end

  test "a minecart that falls hurts its cow, and hits break it into its item", ctx do
    # Not onto a rail, which ends any fall.
    set(ctx.owner, for(dx <- -2..8, dz <- -2..2, do: {{ctx.x + dx, @y - 1, ctx.z + dz}, stone()}))
    {:ok, body} = Body.new("minecraft:minecart")
    at = {ctx.x + 0.5, @y + 12.0, ctx.z + 0.5}
    :ok = Region.place_vehicle(ctx.owner, Store.body_record(body, @cart, at))
    {:ok, cow} = Body.new("minecraft:cow")
    calm = put_in(cow.mob.no_ai, true)
    :ok = Region.drop_items(ctx.owner, [Store.body_record(calm, @cow, at)])
    health = health(ctx.owner)

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:ok, {_, cart, _}} = Store.find(section.entities.store, @cart)
      put_in(section.entities.store.entries[cart].body.velocity, {0.15, 0.0, 0.0})
    end)

    step(ctx, 3)
    assert [{@cow, _, :mob}] = entry(ctx.owner).body.passengers
    until(ctx, 60, fn -> entry(ctx.owner).body.on_ground end)
    step(ctx, 1)
    assert health(ctx.owner) < health

    hit = %{source: Valimc.Living.DamageSource.new(:player_attack), amount: 3.0}
    {:ok, _} = Region.hurt_entity(ctx.owner, @cart, hit)
    {:ok, _} = Region.hurt_entity(ctx.owner, @cart, hit)
    step(ctx, 1)
    assert entry(ctx.owner) == nil
    assert riding(ctx.owner) == nil
    assert dropped(ctx.owner)[item("minecart")] == 1
  end

  defp thing(ctx, name, count, {dx, dy, dz}, uuid) do
    record = %{
      uuid: uuid,
      x: ctx.x + dx + 0.5,
      y: @y + dy,
      z: ctx.z + dz + 0.5,
      stack: ItemStack.new(name, count)
    }

    :ok = Region.drop_items(ctx.owner, [record])
  end

  defp items(owner, uuid \\ @cart) do
    for {_, stack} <- entry(owner, uuid).body.data.items,
        reduce: %{},
        do: (acc -> Map.update(acc, stack.item_id, stack.count, &(&1 + stack.count)))
  end

  test "a hopper minecart takes items and fills the hopper under it until a rail stops it", ctx do
    track(ctx, -2, 2)
    under = {ctx.x, @y - 1, ctx.z}
    set(ctx.owner, [{under, Blocks.default_state("hopper")}])
    put(ctx, "minecraft:hopper_minecart", 0)
    thing(ctx, "apple", 3, {0.6, 0.3, 0.0}, <<11::128>>)
    until(ctx, 10, fn -> items(ctx.owner) != %{} end)
    assert dropped(ctx.owner) == %{}

    until(ctx, 60, fn -> items(ctx.owner) == %{} end)
    {:ok, held} = Valimc.World.Containers.observe(section(ctx).containers, under)
    assert Enum.sum(for %{count: count} <- Tuple.to_list(held.slots), do: count) == 3

    # A chest over one, an item a tick; a powered activator rail stops it.
    {:ok, 1} = Region.kill_entities(ctx.owner, [@cart])
    put(ctx, "minecraft:hopper_minecart", 2)
    chest = {ctx.x + 2, @y + 1, ctx.z}
    set(ctx.owner, [{chest, Blocks.default_state("chest")}])

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:ok, held} = Valimc.World.Containers.observe(section.containers, chest)
      slots = put_elem(held.slots, 0, ItemStack.new("stone", 64))

      {:ok, next, _} =
        Valimc.World.Containers.replace(section.containers, chest, held.revision, slots)

      %{section | containers: next}
    end)

    step(ctx, 10)
    assert items(ctx.owner) == %{item("stone") => 10}

    set(ctx.owner, [{{ctx.x + 2, @y, ctx.z}, rail("activator_rail")}])
    set(ctx.owner, [{{ctx.x + 2, @y - 1, ctx.z}, Blocks.default_state("redstone_block")}])
    step(ctx, 3)
    refute entry(ctx.owner).body.data.enabled
    now = items(ctx.owner)
    step(ctx, 5)
    assert items(ctx.owner) == now
  end

  defp section(ctx), do: Valimc.TestRegion.section(ctx.owner)

  test "a lit TNT minecart spares the rails and lights another, an unlit one bursts them", ctx do
    track(ctx, -4, 4, %{0 => rail("activator_rail")})
    set(ctx.owner, [{{ctx.x, @y, ctx.z + 1}, Blocks.default_state("redstone_block")}])
    dirt = for dx <- -4..4, do: {{ctx.x + dx, @y, ctx.z - 1}, Blocks.default_state("dirt")}
    set(ctx.owner, dirt)
    put(ctx, "minecraft:tnt_minecart", 0)
    put(ctx, "minecraft:tnt_minecart", 3, & &1, @other)
    until(ctx, 3, fn -> entry(ctx.owner).body.data.fuse > 0 end)
    assert entry(ctx.owner).body.data.fuse in 78..80
    until(ctx, 85, fn -> entry(ctx.owner) == nil end)
    # A crater of its own, but every rail and what is under it are there.
    Valimc.TestWait.until(fn -> block(ctx.owner, {ctx.x, @y, ctx.z - 1}) == 0 end)

    for dx <- -4..4 do
      assert Rails.rail?(block(ctx.owner, {ctx.x + dx, @y, ctx.z}))
      assert block(ctx.owner, {ctx.x + dx, @y - 1, ctx.z}) == stone()
    end

    # The other was hit: it goes off in at most two seconds.
    lit = entry(ctx.owner, @other)
    assert lit == nil or lit.body.data.fuse in 0..38
    until(ctx, 40, fn -> entry(ctx.owner, @other) == nil end)
    step(ctx, 5)
    assert Enum.all?(-4..4, &Rails.rail?(block(ctx.owner, {ctx.x + &1, @y, ctx.z})))

    # One that falls beside a rail was never lit. Away from the craters.
    track(ctx, 20, 22)
    {:ok, body} = Body.new("minecraft:tnt_minecart")
    at = {ctx.x + 21.5, @y + 5.0, ctx.z + 1.5}
    :ok = Region.place_vehicle(ctx.owner, Store.body_record(body, @cart, at))
    until(ctx, 30, fn -> entry(ctx.owner) == nil end)
    beside = {ctx.x + 21, @y, ctx.z}
    Valimc.TestWait.until(fn -> not Rails.rail?(block(ctx.owner, beside)) end)
  end

  test "a TNT minecart's blast is whose burning arrow set it off, and what it lights too", ctx do
    track(ctx, -2, 6)
    put(ctx, "minecraft:tnt_minecart", 0)
    put(ctx, "minecraft:tnt_minecart", 4, & &1, @other)
    cow(ctx, 0)
    shooter = %{uuid: <<5::128>>, id: 5, player: true, type: "minecraft:player"}

    hit = %{
      source: Valimc.Living.DamageSource.new(:arrow),
      amount: 2.0,
      attacker: Valimc.Entity.Projectile.attacker(shooter),
      projectile: true,
      ignite: 100,
      burning_arrow: {1.0, 0.0, 0.0}
    }

    assert {:ok, %{hurt: true}} = Region.hurt_entity(ctx.owner, @cart, hit)
    until(ctx, 3, fn -> entry(ctx.owner) == nil end)
    assert %{lit_by: %{uuid: <<5::128>>}} = entry(ctx.owner, @other).body.data
    step(ctx, 1)
    # A player's kill leaves experience, until the other one's blast.
    until(ctx, 25, fn ->
      Enum.any?(store(ctx.owner).entries, &match?({_, %{kind: :orb}}, &1))
    end)
  end

  test "what lights a TNT minecart, and what breaks it" do
    still = %{Cart.data("minecraft:tnt_minecart") | damage: 39.0}
    assert {%{fuse: -1}, true} = Cart.struck(still, 1.0, false, false, 0.0)
    assert {%{fuse: -1}, false} = Cart.struck(%{still | damage: 0.0}, 1.0, false, false, 0.0)
    assert {%{fuse: -1}, true} = Cart.struck(%{still | damage: 0.0}, 1.0, false, true, 0.0)
    # Fire, or broken at speed, lights it instead.
    assert {%{fuse: fuse, lit: true}, false} = Cart.struck(still, 1.0, true, false, 0.0)
    assert fuse in 0..38
    assert {%{lit: true}, false} = Cart.struck(still, 1.0, false, false, 0.04)
    assert {%{fuse: 60}, false} = Cart.struck(%{still | fuse: 60}, 1.0, true, false, 0.0)
    assert Cart.power(still, 0.25, 0.0) == 4.0
    assert Cart.power(still, 0.25, 0.5) == 4.375
    assert Cart.power(still, 100.0, 0.5) == 7.75
  end

  test "a command block minecart runs its command on a powered activator rail", ctx do
    track(ctx, -2, 2, %{0 => rail("detector_rail")})
    comparator = {ctx.x, @y, ctx.z + 1}
    facing = %{"facing" => "north", "mode" => "compare", "powered" => "false"}
    set(ctx.owner, [{comparator, Blocks.state("comparator", facing)}])
    command = "tag @s add ran"

    put(ctx, "minecraft:command_block_minecart", 0, &put_in(&1.data.command, command))
    step(ctx, 6)
    assert %{successes: 0, output: nil} = entry(ctx.owner).body.data
    refute powered?(ctx.owner, comparator)

    set(ctx.owner, [{{ctx.x, @y, ctx.z}, rail("activator_rail")}])
    set(ctx.owner, [{{ctx.x, @y - 1, ctx.z}, Blocks.default_state("redstone_block")}])
    until(ctx, 10, fn -> entry(ctx.owner).body.data.idle == 0 end)
    Valimc.TestWait.until(fn -> entry(ctx.owner).body.data.successes == 1 end)
    assert {:compound, %{"text" => {:string, "[" <> _}}} = entry(ctx.owner).body.data.output
    assert entry(ctx.owner).body.preserved == ~s({Tags:["ran"]})

    # Set anew it has no success; the hidden one needs no command at all.
    assert :ok = Region.ride(ctx.owner, @cart, {:command, "Searge", true})
    assert %{successes: 0, command: "Searge"} = entry(ctx.owner).body.data
    until(ctx, 10, fn -> entry(ctx.owner).body.data.successes == 1 end)

    # A comparator reads the successes on a detector rail.
    set(ctx.owner, [{{ctx.x, @y, ctx.z}, rail("detector_rail")}])
    until(ctx, 30, fn -> powered?(ctx.owner, comparator) end)
  end

  test "a minecart stored before it was modelled gets its data, and its mineshaft's loot" do
    {:ok, body} = Body.new("minecraft:chest_minecart")
    old = ~s({LootTable:"minecraft:chests/abandoned_mineshaft",LootTableSeed:7L})
    record = Body.record(body) |> Map.merge(%{data: %{}, preserved: old})
    assert {:ok, restored} = Body.restore(record)
    assert %{loot_table: "minecraft:chests/abandoned_mineshaft", loot_seed: 7} = restored.data
    assert Map.keys(restored.data) == Map.keys(Cart.data("minecraft:chest_minecart"))
    assert restored.preserved == nil
  end

  test "which blocks are rails and which of them slope" do
    slope = Blocks.state("powered_rail", %{"shape" => "ascending_north"})
    assert Rails.rail?(slope) and Rails.slope?(slope)
    assert Rails.rail?(rail("detector_rail")) and not Rails.slope?(rail("detector_rail"))
    refute Rails.rail?(stone()) or Rails.slope?(stone())
  end
end
