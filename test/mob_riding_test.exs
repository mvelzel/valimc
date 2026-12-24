defmodule Valimc.MobRidingTest do
  @moduledoc """
  A mob riding a mob in an owner (VMC-044e4): a pillager saved on a
  ravager is seated on its back each tick and keeps its vehicle in its
  record; a rider whose vehicle never comes stands alone; a dead ravager
  puts its rider down, and a spear's charge throws one off (VMC-046f3).
  """
  use ExUnit.Case, async: false
  alias Valimc.Entity.{Body, Store}
  alias Valimc.TestScope
  alias Valimc.World.Region

  @ravager <<1::128>>
  @rider <<2::128>>

  setup do
    nonce = System.unique_integer([:positive])
    key = {76_000 + rem(nonce, 333) * 3, 3300}
    base = Path.join(System.tmp_dir!(), "valimc-riding-#{nonce}")

    TestScope.isolate(TestScope.neighborhood(key),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {:ok, owner} = Valimc.TestWorld.item_owner(key)
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 8, rz * 128 + 8}
    stone = Valimc.Data.Blocks.default_state("stone")

    for x <- (x0 - 6)..(x0 + 6),
        z <- (z0 - 6)..(z0 + 6),
        do: Valimc.TestBlocks.set({x, 63, z}, stone)

    on_exit(fn ->
      for k <- TestScope.neighborhood(key), {pid, _} <- Valimc.TestWorld.registered(k) do
        try do
          TestScope.kill(pid)
        catch
          :exit, _ -> :ok
        end
      end

      File.rm_rf(base)
    end)

    %{key: key, owner: owner, at: {x0 + 0.5, z0 + 0.5}}
  end

  defp record(type, uuid, position, vehicle \\ nil) do
    {:ok, body} = Body.new(type)
    body = %{body | mob: %{body.mob | vehicle: vehicle}}
    Store.body_record(body, uuid, position)
  end

  defp entry(ctx, uuid) do
    store = Valimc.TestRegion.section(ctx.owner).entities.store

    case Store.find(store, uuid) do
      {:ok, {_, id, _}} -> Valimc.TestBodies.entry(store.entries[id])
      _ -> nil
    end
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    for _ <- 1..ticks, do: Region.step({pid, nil}, 1)
  end

  # `positionRider`: the ravager's passenger attachment (0, 2.2625,
  # -0.0625) turned by its yaw, less the pillager's vehicle attachment
  # (0, 0.6, 0).
  defp seat(%{entity: %{x: x, y: y, z: z}, body: %{yaw: yaw}}) do
    r = yaw * :math.pi() / 180
    {x + 0.0625 * :math.sin(r), y + 2.2625 - 0.6000000238418579, z - 0.0625 * :math.cos(r)}
  end

  defp close?({ax, ay, az}, {bx, by, bz}),
    do: abs(ax - bx) < 1.0e-3 and abs(ay - by) < 1.0e-3 and abs(az - bz) < 1.0e-3

  test "a rider sits on the ravager's back as it moves and keeps it saved", ctx do
    {x, z} = ctx.at
    # The rider first: its section links it once its vehicle arrives.
    records = [
      record("minecraft:pillager", @rider, {x, 64.0, z}, @ravager),
      record("minecraft:ravager", @ravager, {x, 66.0, z})
    ]

    :ok = Region.drop_items(ctx.owner, records)

    for _ <- 1..30 do
      step(ctx, 1)
      ravager = entry(ctx, @ravager)
      rider = entry(ctx, @rider)
      at = {rider.entity.x, rider.entity.y, rider.entity.z}
      assert close?(at, seat(ravager)), "#{inspect(at)} vs #{inspect(seat(ravager))}"
    end

    # It fell to the ground carrying its rider, which takes no fall.
    assert entry(ctx, @ravager).entity.y == 64.0
    rider = entry(ctx, @rider)
    assert rider.body.mob.vehicle == @ravager
    assert rider.body.mob.living.health.value == rider.body.mob.living.health.maximum
    assert entry(ctx, @ravager).body.mob.vehicle == nil
  end

  test "a rider whose vehicle never comes stands alone", ctx do
    {x, z} = ctx.at

    :ok =
      Region.drop_items(ctx.owner, [record("minecraft:pillager", @rider, {x, 64.0, z}, @ravager)])

    step(ctx, 2)
    assert entry(ctx, @rider).body.mob.vehicle == nil
  end

  test "a dead ravager puts its rider down", ctx do
    {x, z} = ctx.at

    records = [
      record("minecraft:ravager", @ravager, {x, 64.0, z}),
      record("minecraft:pillager", @rider, {x, 64.0, z}, @ravager)
    ]

    :ok = Region.drop_items(ctx.owner, records)
    step(ctx, 2)
    assert entry(ctx, @rider).body.mob.vehicle == @ravager
    {:ok, _} = Region.kill_entities(ctx.owner, [@ravager])
    step(ctx, 25)
    assert entry(ctx, @ravager) == nil
    rider = entry(ctx, @rider)
    assert rider.body.mob.vehicle == nil
    assert rider.entity.y >= 64.0
  end

  # VMC-096: a farm loses a body every tick, and its other mobs go on.
  test "the tick a body goes in, the others move", ctx do
    {x, z} = ctx.at

    :ok =
      Region.drop_items(ctx.owner, [
        record("minecraft:ravager", @ravager, {x, 64.0, z}),
        record("minecraft:pillager", @rider, {x + 3, 64.0, z})
      ])

    step(ctx, 1)
    # What a tick adds to its idle time.
    idle = entry(ctx, @rider).idle
    assert idle > 0
    {:ok, _} = Region.kill_entities(ctx.owner, [@ravager])
    step(ctx, 25)
    assert entry(ctx, @ravager) == nil
    assert entry(ctx, @rider).idle == idle * 26
  end

  # `Zombie.finalizeSpawn`'s chicken jockey (VMC-046f1): one baby in twenty
  # looks for a chicken near it that nobody rides.
  test "a baby zombie rides a chicken that stands near it", ctx do
    {x, z} = ctx.at
    {:ok, chicken} = Body.new("minecraft:chicken")
    hen = Store.body_record(%{chicken | no_gravity: true}, @ravager, {x + 2, 64.0, z})
    :ok = Region.drop_items(ctx.owner, [hen])

    baby =
      Enum.find_value(0..60, fn round ->
        ids = for i <- 1..50, do: <<9::64, round * 50 + i::64>>

        zombies =
          for id <- ids do
            {:ok, zombie} = Body.spawned("minecraft:zombie", :natural)
            Store.body_record(zombie, id, {x, 64.0, z})
          end

        :ok = Region.drop_items(ctx.owner, zombies)
        step(ctx, 1)
        riders = Enum.filter(ids, &(entry(ctx, &1).body.mob.vehicle == @ravager))
        {:ok, _} = Region.kill_entities(ctx.owner, ids -- riders)
        assert length(riders) < 2
        List.first(riders)
      end)

    assert baby != nil
    assert entry(ctx, @ravager).body.data.jockey
    step(ctx, 1)
    %{body: body, entity: rider} = entry(ctx, baby)
    assert body.data.baby and body.mob.vehicle == @ravager
    hen = entry(ctx, @ravager).entity
    assert abs(rider.x - hen.x) < 0.2 and abs(rider.z - hen.z) < 0.2 and rider.y > hen.y

    # Its rider dead, the chicken lives on, still a jockey's.
    {:ok, _} = Region.kill_entities(ctx.owner, [baby])
    step(ctx, 25)
    assert entry(ctx, baby) == nil
    assert %{body: %{data: %{jockey: true}}} = entry(ctx, @ravager)
  end

  # VMC-044e7: a raid's harness kills a wave at once. Removing the first of
  # the two puts the other down, which changes its entry; the second goes
  # all the same, and the owner lives on.
  test "a ravager and its rider killed together both go", ctx do
    {x, z} = ctx.at

    records = [
      record("minecraft:ravager", @ravager, {x, 64.0, z}),
      record("minecraft:pillager", @rider, {x, 64.0, z}, @ravager)
    ]

    :ok = Region.drop_items(ctx.owner, records)
    step(ctx, 2)
    assert entry(ctx, @rider).body.mob.vehicle == @ravager
    assert {:ok, 2} = Region.kill_entities(ctx.owner, [@ravager, @rider])
    step(ctx, 25)
    assert entry(ctx, @ravager) == nil and entry(ctx, @rider) == nil
    assert Process.alive?(elem(ctx.owner, 0))
  end

  # `ConversionType.SINGLE` (VMC-046f2): a pig struck by lightning between a
  # ravager and a pillager; the zombified piglin sits where it sat.
  test "a mob that becomes another keeps its seat, its rider and its lead", ctx do
    {x, z} = ctx.at
    pig = <<3::128>>
    lead = {:knot, {floor(x) + 3, 64, floor(z)}}

    records =
      for {type, uuid, vehicle} <- [
            {"minecraft:ravager", @ravager, nil},
            {"minecraft:pig", pig, @ravager},
            {"minecraft:pillager", @rider, pig}
          ] do
        record = record(type, uuid, {x, 64.0, z}, vehicle)
        %{record | mob: Map.put(record.mob, :no_ai, true)}
      end

    records =
      Enum.map(records, fn
        %{uuid: ^pig} = r -> %{r | mob: Map.put(r.mob, :leash, %{holder: lead})}
        r -> r
      end)

    :ok = Region.drop_items(ctx.owner, records)
    step(ctx, 1)
    assert entry(ctx, @rider).body.mob.vehicle == pig

    :ok = Region.drop_items(ctx.owner, [Valimc.World.Lightning.record({x, 65.0, z})])
    strike = fn _ -> with [_ | _] <- step(ctx, 1), do: zombified(ctx) end
    assert piglin = Enum.find_value(1..10, strike)
    assert entry(ctx, pig) == nil
    assert piglin.body.mob.vehicle == @ravager
    assert piglin.body.mob.leash.holder == lead
    step(ctx, 1)
    rider = entry(ctx, @rider)
    assert rider.body.mob.vehicle == piglin.entity.uuid
    assert rider.entity.y > entry(ctx, piglin.entity.uuid).entity.y
  end

  test "a zombie's charge throws a villager off its pig", ctx do
    {x, z} = ctx.at
    {pig, steed, zombie} = {<<3::128>>, <<4::128>>, <<5::128>>}
    spear = %{mainhand: Valimc.Protocol.ItemStack.new("minecraft:iron_spear")}

    records =
      for {type, uuid, at, vehicle, own} <- [
            {"minecraft:pig", pig, x + 4.0, nil, %{no_ai: true}},
            {"minecraft:villager", @rider, x + 4.0, pig, %{no_ai: true}},
            {"minecraft:zombie_horse", steed, x - 5.0, nil, %{}},
            {"minecraft:zombie", zombie, x - 5.0, steed, %{equipment: spear}}
          ] do
        record = record(type, uuid, {at, 64.0, z}, vehicle)
        %{record | mob: Map.merge(record.mob, own)}
      end

    :ok = Region.drop_items(ctx.owner, records)
    step(ctx, 1)
    assert entry(ctx, @rider).body.mob.vehicle == pig

    thrown = fn _ ->
      step(ctx, 1)
      entry(ctx, @rider).body.mob.vehicle == nil
    end

    assert Enum.any?(1..200, thrown)
    villager = entry(ctx, @rider)
    assert villager.body.mob.living.health.value < 20.0
    assert Body.alive?(entry(ctx, pig).body)
    assert entry(ctx, zombie).body.mob.vehicle == steed
  end

  # `Shulker.startRiding` and `stopRiding`; a pig lets its rider off beside
  # it (`Animal.getDismountLocationForPassenger`).
  test "a shulker on a pig sits on its floor, and gets off beside it", ctx do
    {x, z} = ctx.at

    records =
      for {type, uuid} <- [{"minecraft:pig", @ravager}, {"minecraft:shulker", @rider}] do
        record = record(type, uuid, {x, 64.0, z})
        %{record | mob: Map.put(record.mob, :no_ai, type == "minecraft:pig")}
      end

    records = List.update_at(records, 1, &put_in(&1.data.attach_face, 1))
    :ok = Region.drop_items(ctx.owner, records)
    assert :ok = ride(ctx, {:mount, @rider})
    step(ctx, 5)
    shulker = entry(ctx, @rider)
    assert shulker.body.mob.vehicle == @ravager and shulker.body.data.attach_face == 0
    assert shulker.entity.y > 64.5

    assert :ok = ride(ctx, {:dismount, @rider})
    step(ctx, 1)
    shulker = entry(ctx, @rider)
    assert shulker.body.mob.vehicle == nil
    {dx, dz} = {abs(shulker.entity.x - x), abs(shulker.entity.z - z)}
    assert shulker.entity.y == 64.0 and max(dx, dz) == 1.0
  end

  defp ride(ctx, action) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    Region.ride(ctx.owner, @ravager, action)
  end

  defp zombified(ctx) do
    store = Valimc.TestRegion.section(ctx.owner).entities.store

    Enum.find_value(store.entries, fn {_, entry} ->
      match?(%{body: %{type: "minecraft:zombified_piglin"}}, entry) &&
        Valimc.TestBodies.entry(entry)
    end)
  end
end
