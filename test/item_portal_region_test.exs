defmodule Valimc.ItemPortalRegionTest do
  # Store through portals (VMC-026c) between live owners. Serial: the End's
  # arrival platform is shared by every test that enters the End.
  use ExUnit.Case, async: false
  @moduletag timeout: 240_000
  alias Valimc.World.Dimension
  alias Valimc.Entity.ItemMotionState
  alias Valimc.TestScope
  alias Valimc.World.Portal.Access
  alias Valimc.Blocks.PortalBlocks
  alias Valimc.Protocol.ItemStack
  alias Valimc.Entity.Store
  alias Valimc.World.Region

  setup context do
    nonce = System.unique_integer([:positive])
    key = context[:key] || {50_000 + rem(nonce, 300) * 3, 3000}
    base = Path.join(System.tmp_dir!(), "valimc-item-portal-#{nonce}")
    old = Valimc.config(:world_path)
    # The source region simulates its items when stepped; every other owner
    # (the Nether's, the End's) runs in the same world.
    TestScope.isolate(TestScope.neighborhood(key),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual
    )

    Application.put_env(:valimc, :world_path, base)
    File.mkdir_p!(base)

    on_exit(fn ->
      for k <- TestScope.neighborhood(key),
          {pid, _} <- Valimc.TestWorld.registered(k),
          do: TestScope.kill(pid)

      elsewhere = [{{{:"$1", :_, :_}, :"$2", :_}, [{:"=/=", :"$1", :overworld}], [:"$2"]}]

      for pid <- Registry.select(Valimc.RegionRegistry, elsewhere),
          do: DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)

      schedulers = [{{{:_, :"$1"}, :"$2", :_}, [{:"=/=", :"$1", :overworld}], [:"$2"]}]

      for pid <- Registry.select(Valimc.Worldgen.Schedulers, schedulers),
          do: DynamicSupervisor.terminate_child(Valimc.Worldgen.SchedulerSupervisor, pid)

      Application.put_env(:valimc, :world_path, old)
      # A killed owner's writer may still finish a file; the run's folder goes last.
      File.rm_rf(base)
    end)

    {rx, rz} = key
    %{key: key, base: base, origin: {rx * 128 + 40, 64, rz * 128 + 40}}
  end

  # An item at `position` falling, written before its owner starts.
  defp seed(ctx, position, dimension \\ :overworld) do
    {x, y, z} = position

    record = %{
      uuid: <<7::128>>,
      x: x,
      y: y,
      z: z,
      stack: ItemStack.new("diamond", 2),
      motion: %ItemMotionState{velocity: {0.0, -0.2, 0.0}, age: 30, pickup_delay: 5}
    }

    region = Valimc.Data.Grid.region_key(Valimc.Data.Grid.chunk_key(x, z))

    Valimc.TestDisk.write(Dimension.storage(ctx.base, dimension), region, :items, %{
      records: [record]
    })

    Dimension.within(dimension, fn -> elem(Valimc.TestWorld.item_owner(region), 1) end)
  end

  defp resource(owner), do: Valimc.TestRegion.section(owner)

  # Step the source owner tick by tick until `fun` holds.
  defp run(owner, fun) do
    TestScope.simulate(owner, resource(owner).key)

    Valimc.TestWait.until(fn ->
      fun.() ||
        (
          Region.step(owner, 1)
          nil
        )
    end)
  end

  defp holds?(owner, uuid),
    do: match?({:ok, _}, Store.find(resource(owner).entities.store, uuid))

  # The entity `uuid` (the item by default), searched in the regions around
  # `position` of `dimension`.
  defp found(dimension, {x, _, z}, uuid \\ <<7::128>>) do
    Dimension.within(dimension, fn ->
      Valimc.Data.Grid.region_key(Valimc.Data.Grid.chunk_key(x, z))
      |> TestScope.neighborhood()
      |> Enum.find_value(fn key ->
        {:ok, owner} = Valimc.TestWorld.item_owner(key)

        case Store.find(resource(owner).entities.store, uuid) do
          {:ok, {_, id, _}} -> Valimc.TestBodies.entry(resource(owner).entities.store.entries[id])
          _ -> nil
        end
      end)
    end)
  end

  defp frame({x, y, z}) do
    for dx <- -1..2, dy <- -1..3, dx in [-1, 2] or dy in [-1, 3] do
      {{x + dx, y + dy, z}, PortalBlocks.obsidian()}
    end
  end

  # From here the new portal stands across the border of two sections.
  @tag key: {50_024, 3000}
  test "an item falling into a nether portal arrives in a new Nether portal, keeping its stack",
       ctx do
    {x, y, z} = ctx.origin
    portal = for dx <- 0..1, dy <- 0..2, do: {{x + dx, y + dy, z}, PortalBlocks.portal(:x)}
    source = seed(ctx, {x + 1.0, y + 2.5, z + 0.5})
    :ok = Access.commit(frame(ctx.origin) ++ portal)

    run(source, fn ->
      not holds?(source, <<7::128>>) and resource(source).entities.store.ledger.outgoing == nil
    end)

    approx = {(x + 1.0) / 8, 64.0, (z + 0.5) / 8}
    entry = Valimc.TestWait.until(fn -> found(:the_nether, approx) end)
    position = {entry.entity.x, entry.entity.y, entry.entity.z}
    {ax, ay, az} = position
    assert abs(ax - elem(approx, 0)) < 17 and abs(az - elem(approx, 2)) < 17
    cell = {floor(ax), floor(ay), floor(az)}
    read = Dimension.within(:the_nether, fn -> Access.reader() end)
    assert PortalBlocks.portal?(Dimension.within(:the_nether, fn -> read.(cell) end))
    assert entry.stack == ItemStack.new("diamond", 2)
    assert entry.motion.portal_cooldown > 0 and entry.motion.age >= 30
    assert entry.entity.uuid == <<7::128>>
  end

  test "an orb and a zombie pass a nether portal and arrive with their state (VMC-026d)", ctx do
    {x, y, z} = ctx.origin
    portal = for dx <- 0..1, dy <- 0..2, do: {{x + dx, y + dy, z}, PortalBlocks.portal(:x)}
    {:ok, zombie} = Valimc.Entity.Body.new("minecraft:zombie")
    hurt = put_in(zombie.mob.living.health.value, 13.0)
    mob = Store.body_record(hurt, <<9::128>>, {x + 1.0, y + 0.5, z + 0.5})

    orb = %{
      kind: :orb,
      uuid: <<8::128>>,
      x: x + 1.0,
      y: y + 1.5,
      z: z + 0.5,
      value: 7,
      count: 3,
      age: 40
    }

    region = Valimc.Data.Grid.region_key(Valimc.Data.Grid.chunk_key(x, z))
    Valimc.TestDisk.write(ctx.base, region, :items, %{records: [orb, mob]})
    {:ok, source} = Valimc.TestWorld.item_owner(region)
    :ok = Access.commit(frame(ctx.origin) ++ portal)

    run(source, fn ->
      not holds?(source, <<8::128>>) and not holds?(source, <<9::128>>) and
        resource(source).entities.store.ledger.outgoing == nil
    end)

    approx = {(x + 1.0) / 8, 64.0, (z + 0.5) / 8}
    arrived = Valimc.TestWait.until(fn -> found(:the_nether, approx, <<8::128>>) end)
    assert %{value: 7, count: 3} = arrived
    assert arrived.motion.portal_cooldown > 0
    zombie = Valimc.TestWait.until(fn -> found(:the_nether, approx, <<9::128>>) end)
    assert zombie.body.type == "minecraft:zombie" and zombie.body.portal_cooldown > 0
    assert zombie.body.mob.living.health.value == 13.0
  end

  test "a chest boat takes the cow in it through a nether portal (VMC-046a4)", ctx do
    {x, y, z} = ctx.origin
    portal = for dx <- 0..1, dy <- 0..2, do: {{x + dx, y + dy, z}, PortalBlocks.portal(:x)}
    {:ok, boat} = Valimc.Entity.Body.new("minecraft:oak_chest_boat")
    boat = put_in(boat.data.items, %{3 => ItemStack.new("diamond", 5)})
    {:ok, cow} = Valimc.Entity.Body.new("minecraft:cow")
    cow = %{cow | mob: %{cow.mob | vehicle: <<8::128>>, no_ai: true}}
    at = {x + 1.0, y * 1.0, z + 0.5}
    records = [Store.body_record(boat, <<8::128>>, at), Store.body_record(cow, <<9::128>>, at)]
    region = Valimc.Data.Grid.region_key(Valimc.Data.Grid.chunk_key(x, z))
    Valimc.TestDisk.write(ctx.base, region, :items, %{records: records})
    {:ok, source} = Valimc.TestWorld.item_owner(region)
    :ok = Access.commit(frame(ctx.origin) ++ portal)

    run(source, fn ->
      not holds?(source, <<8::128>>) and resource(source).entities.store.ledger.outgoing == nil
    end)

    refute holds?(source, <<9::128>>)
    approx = {(x + 1.0) / 8, 64.0, (z + 0.5) / 8}
    boat = Valimc.TestWait.until(fn -> found(:the_nether, approx, <<8::128>>) end)
    assert boat.body.data.items == %{3 => ItemStack.new("diamond", 5)}
    cow = Valimc.TestWait.until(fn -> found(:the_nether, approx, <<9::128>>) end)
    assert cow.body.mob.vehicle == <<8::128>>
    assert abs(cow.entity.x - boat.entity.x) < 1.0 and abs(cow.entity.z - boat.entity.z) < 1.0
  end
end
