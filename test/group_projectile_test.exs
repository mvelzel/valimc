defmodule Valimc.GroupProjectileTest do
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Body, EffectCloud, Projectile, Store}
  alias Valimc.Storage.{Log, RegionLog}
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup _ctx do
    nonce = System.unique_integer([:positive])
    a = {119_000 + rem(nonce, 3333) * 3, 2400}
    b = {elem(a, 0) + 1, elem(a, 1)}
    far = {elem(a, 0) + 2, elem(a, 1)}
    base = Path.join(System.tmp_dir!(), "valimc-group-shots-#{nonce}")

    TestScope.isolate([a, b, far],
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false,
      item_simulation: true
    )

    on_exit(fn ->
      for key <- [a, b, far],
          {pid, _} <- Valimc.TestWorld.registered(key),
          do: TestScope.kill(pid)

      File.rm_rf(base)
    end)

    {:ok, {pa, ea}} = Valimc.TestWorld.owner(a)
    {:ok, {pb, eb}} = Valimc.TestWorld.owner(b)
    {:ok, [_]} = Region.hand_over(pb, pa)
    Valimc.TestWait.until(fn -> match?({^pa, _, _}, Valimc.TestWorld.lookup(b)) end)
    for {key, epoch} <- [{a, ea}, {b, eb}], do: :ok = TestScope.simulate({pa, epoch}, key)

    %{
      a: a,
      b: b,
      far: far,
      base: base,
      pa: pa,
      ea: ea,
      eb: eb,
      edge: elem(b, 0) * 128.0,
      z: elem(a, 1) * 128.0
    }
  end

  defp body(type) do
    {:ok, body} = Body.new(type)
    put_in(body.mob.no_ai, true)
  end

  defp entry(owner, uuid) do
    store = Valimc.TestRegion.section(owner).entities.store

    case Store.find(store, uuid) do
      {:ok, {_, id, _}} -> Valimc.TestBodies.entry(store.entries[id])
      _ -> nil
    end
  end

  defp record(body, n, at), do: Store.body_record(body, <<n::128>>, at)

  defp arrow(damage \\ 2.0, speed \\ 3.0) do
    owner = %{uuid: <<501::128>>, id: 900, player: true, type: "minecraft:player"}

    arrow =
      Projectile.new("minecraft:arrow", owner) |> Projectile.shoot({1.0, 0.0, 0.0}, speed, 0.0)

    %{arrow | data: %{arrow.data | damage: damage}}
  end

  # VMC-097i, `LivingEntity.isInWall`.
  test "a mob with its head in a block suffocates, a sleeping fox and a cow under glass do not",
       c do
    owner = {c.pa, c.ea}
    {x, z} = {floor(c.edge) - 20, floor(c.z) + 20}
    state = &Valimc.Data.Blocks.default_state/1

    cells =
      for dx <- -1..13, dz <- -1..1, into: %{}, do: {{x + dx, 79, z + dz}, state.("stone")}

    over = %{
      {x, 81, z} => state.("stone"),
      {x + 4, 81, z} => state.("glass"),
      {x + 8, 80, z} => state.("stone")
    }

    {:ok, observed} = Region.observe_blocks(owner, Map.keys(Map.merge(cells, over)))
    {:ok, _} = Region.set_blocks(owner, observed.fence, Map.merge(cells, over))
    fox = put_in(body("minecraft:fox").data[:asleep], true)

    :ok =
      Region.drop_items(owner, [
        record(body("minecraft:cow"), 1, {x + 0.5, 80.0, z + 0.5}),
        record(body("minecraft:cow"), 2, {x + 4.5, 80.0, z + 0.5}),
        record(fox, 3, {x + 8.5, 80.0, z + 0.5})
      ])

    {:ok, _} = Region.step(owner, 25)
    # A point every ten ticks, its hurt time.
    assert entry(owner, <<1::128>>).body.mob.living.health.value == 7.0
    assert entry(owner, <<2::128>>).body.mob.living.health.value == 10.0
    assert entry(owner, <<3::128>>).body.mob.living.health.value == 10.0
  end

  # VMC-060a: the uuid of a file or a command, `Projectile.getOwner`.
  test "an arrow finds the owner its file names far away in the group", c do
    # Two sections on, past those whose entities a projectile can meet.
    {:ok, {pid, epoch}} = Valimc.TestWorld.owner(c.far)
    {:ok, [_]} = Region.hand_over(pid, c.pa)
    pa = c.pa
    Valimc.TestWait.until(fn -> match?({^pa, _, _}, Valimc.TestWorld.lookup(c.far)) end)
    :ok = TestScope.simulate({pa, epoch}, c.far)
    [a, far] = [{pa, c.ea}, {pa, epoch}]
    owner = %{uuid: <<531::128>>, id: 0, player: false}
    arrow = Projectile.new("minecraft:arrow", owner)
    arrow = %{arrow | no_gravity: true, velocity: {0.0, 0.1, 0.0}}
    stranger = put_in(arrow.data.owner.uuid, <<539::128>>)
    cow = %{body("minecraft:cow") | no_gravity: true}
    :ok = Region.drop_items(far, [record(cow, 531, {c.edge + 140.5, 80.0, c.z + 20.5})])

    :ok =
      Region.drop_items(a, [
        record(arrow, 532, {c.edge - 100.5, 80.0, c.z + 20.5}),
        record(stranger, 533, {c.edge - 90.5, 80.0, c.z + 20.5})
      ])

    {:ok, _} = Region.step(a, 1)
    id = entry(far, <<531::128>>).entity.entity_id

    assert %{id: ^id, player: false, type: "minecraft:cow"} =
             entry(a, <<532::128>>).body.data.owner

    assert %{id: 0} = entry(a, <<533::128>>).body.data.owner
  end

  # VMC-097i, `AbstractThrownPotion.affectEntitiesAround`.
  test "a water bottle hurts what water hurts, puts out fires and wets an axolotl", c do
    owner = {c.pa, c.ea}
    {x, z} = {c.edge - 20.0, c.z + 20.0}
    floor = for dx <- -6..6, dz <- -6..6, do: {floor(x) + dx, 79, floor(z) + dz}
    stone = Valimc.Data.Blocks.default_state("stone")

    for part <- Enum.chunk_every(floor, 60) do
      {:ok, observed} = Region.observe_blocks(owner, part)
      {:ok, _} = Region.set_blocks(owner, observed.fence, Map.new(part, &{&1, stone}))
    end

    burning = put_in(body("minecraft:cow").mob.living.fire_ticks, 400)
    dry = put_in(body("minecraft:axolotl").mob.living.air_supply, 1000)

    :ok =
      Region.drop_items(owner, [
        record(body("minecraft:enderman"), 1, {x + 1.5, 80.0, z}),
        record(burning, 2, {x - 1.5, 80.0, z}),
        record(dry, 3, {x, 80.0, z + 3.9}),
        record(put_in(burning.mob.living.fire_ticks, 400), 4, {x, 80.0, z - 4.3})
      ])

    water = %{
      Valimc.Protocol.ItemStack.new("splash_potion")
      | components: %{
          "minecraft:potion_contents" => %{
            Valimc.Protocol.PotionContents.empty()
            | potion: Valimc.Data.PotionTypes.id("water")
          }
        }
    }

    shooter = %{uuid: <<501::128>>, id: 900, player: true, type: "minecraft:player"}
    bottle = Projectile.new("minecraft:splash_potion", shooter, water)
    bottle = %{bottle | velocity: {0.0, -0.5, 0.0}}
    :ok = Region.drop_items(owner, [record(bottle, 5, {x, 80.6, z})])
    {:ok, _} = Region.step(owner, 3)

    assert entry(owner, <<5::128>>) == nil
    assert entry(owner, <<1::128>>).body.mob.living.health.value == 39.0
    assert entry(owner, <<2::128>>).body.mob.living.fire_ticks <= 0
    # Out of four blocks, it burns on; the box still wets the axolotl.
    assert entry(owner, <<4::128>>).body.mob.living.fire_ticks > 300
    assert entry(owner, <<3::128>>).body.mob.living.air_supply in 2790..2800
  end

  test "mob travel and living timers run once across either section direction", c do
    TestScope.isolate([c.a, c.b], mob_goals: false)
    a = {c.pa, c.ea}
    b = {c.pa, c.eb}

    for {owner, n, x, z, vx} <- [
          {a, 631, c.edge - 1.5, c.z + 20.5, 4.0},
          {b, 632, c.edge + 1.5, c.z + 40.5, -4.0},
          {a, 633, c.edge - 20.5, c.z + 60.5, 4.0}
        ] do
      {:ok, body} = Body.new("minecraft:husk")
      body = %{body | no_gravity: true, velocity: {vx, 0.0, 0.0}}
      :ok = Region.drop_items(owner, [record(body, n, {x, 80.0, z})])

      # Its hurt cooldown lives beside its record: a section carries it on.
      Valimc.TestRegion.replace_section(owner, fn section ->
        {:ok, {_, id, _}} = Store.find(section.entities.store, <<n::128>>)
        cooling = &put_in(&1.mob.living.health.cooldown, 20)

        put_in(
          section.entities.store,
          Valimc.TestBodies.replace(section.entities.store, id, cooling)
        )
      end)
    end

    {:ok, _} = Region.step(a, 1)
    east = entry(b, <<631::128>>)
    west = entry(a, <<632::128>>)
    same = entry(a, <<633::128>>)
    assert_in_delta east.entity.x, c.edge + 2.5, 1.0e-7
    assert_in_delta west.entity.x, c.edge - 2.5, 1.0e-7
    assert_in_delta same.entity.x, c.edge - 16.5, 1.0e-7
    assert east.body.velocity == same.body.velocity
    assert elem(west.body.velocity, 0) == -elem(same.body.velocity, 0)
    assert Enum.all?([east, west, same], &(&1.body.mob.living.health.cooldown == 19))
    assert Enum.all?([east, west, same], &(&1.lived == 1))
    {:ok, _} = Region.step(a, 1)
    east2 = entry(b, <<631::128>>)
    same2 = entry(a, <<633::128>>)
    assert_in_delta east2.entity.x - east.entity.x, elem(east.body.velocity, 0), 1.0e-7
    assert east2.body.velocity == same2.body.velocity
    assert east2.body.mob.living.health.cooldown == 18
    assert east2.lived == 2
    record = Store.record(east2)
    refute Map.has_key?(record, :simulated_tick) or Map.has_key?(record, :aged_tick)
    refute Map.has_key?(record, :spawn_body) or Map.has_key?(record, :entity_counters)
    {:ok, reloaded} = Store.restore(c.b, [record])
    {:ok, {_, id, _}} = Store.find(reloaded, <<631::128>>)
    # A native mob (VMC-081d) keeps its tick in its section, not its entry.
    refute Store.simulated?(reloaded.entries[id], Map.get(east2, :simulated_tick))
    assert Map.get(reloaded.entries[id], :aged_tick) == nil
  end

  test "dropped items and XP orbs keep one age and movement tick across adoption", c do
    a = {c.pa, c.ea}
    b = {c.pa, c.eb}
    motion = %Valimc.Entity.ItemMotionState{velocity: {4.0, 0.0, 0.0}, no_gravity: true}

    for {kind, n, z} <- [{:item, 661, c.z + 20.5}, {:orb, 662, c.z + 40.5}] do
      record = %{kind: kind, uuid: <<n::128>>, x: c.edge - 1.5, y: 80.0, z: z, motion: motion}

      record =
        case kind do
          :item -> Map.put(record, :stack, Valimc.Protocol.ItemStack.new("stone"))
          :orb -> Map.merge(record, %{value: 1, count: 1, age: 0})
        end

      :ok = Region.drop_items(a, [record])
    end

    {:ok, _} = Region.step(a, 1)
    before = for n <- [661, 662], into: %{}, do: {n, entry(b, <<n::128>>)}
    for {_, crossed} <- before, do: assert_in_delta(crossed.entity.x, c.edge + 2.5, 1.0e-7)
    assert before[661].motion.age == 1
    assert before[662].age == 1
    {:ok, _} = Region.step(a, 1)

    for n <- [661, 662] do
      after_tick = entry(b, <<n::128>>)

      assert_in_delta after_tick.entity.x - before[n].entity.x,
                      elem(before[n].motion.velocity, 0),
                      1.0e-7
    end

    assert entry(b, <<661::128>>).motion.age == 2
    assert entry(b, <<662::128>>).age == 2
  end

  test "an arrow and primed TNT simulate once when adopted by a later section", c do
    a = {c.pa, c.ea}
    b = {c.pa, c.eb}
    shot = %{arrow() | no_gravity: true, velocity: {4.0, 0.0, 0.0}}
    {:ok, tnt} = Body.new("minecraft:tnt")
    tnt = %{tnt | no_gravity: true, velocity: {4.0, 0.0, 0.0}}

    for {body, n, z} <- [{shot, 641, c.z + 20.5}, {tnt, 642, c.z + 40.5}] do
      :ok = Region.drop_items(a, [record(body, n, {c.edge - 1.5, 80.0, z})])
      :ok = Region.drop_items(a, [record(body, n + 10, {c.edge - 20.5, 80.0, z})])
    end

    {:ok, _} = Region.step(a, 1)

    for n <- [641, 642] do
      crossed = entry(b, <<n::128>>)
      reference = entry(a, <<n + 10::128>>)
      assert_in_delta crossed.entity.x, c.edge + 2.5, 1.0e-7
      assert crossed.body.velocity == reference.body.velocity
      assert crossed.body.data == reference.body.data
    end

    assert entry(b, <<641::128>>).body.data.age == 1
    assert entry(b, <<642::128>>).body.data.fuse == 79
    {:ok, _} = Region.step(a, 1)
    assert entry(b, <<641::128>>).body.data.age == 2
    assert entry(b, <<642::128>>).body.data.fuse == 78
  end

  test "an opening lid displaces local mobs before or after their own turn without a second tick",
       c do
    TestScope.isolate([c.a, c.b], mob_goals: false)
    owner = {c.pa, c.ea}

    {_, delta} =
      Valimc.Native.mob_oracle_body_opening(
        4,
        0.5,
        Valimc.Data.Float32.round(0.55),
        {0.0, 0.0, 0.0}
      )

    dx = elem(delta, 0)

    for {source_first, n, z} <- [{true, 701, c.z + 20.5}, {false, 711, c.z + 40.5}] do
      x = c.edge - 8.5
      shell = body("minecraft:shulker")
      shell = %{shell | data: %{shell.data | attach_face: 4, peek: 100, peek_amount: 0.5}}
      {:ok, mover} = Body.new("minecraft:husk")
      mover = %{mover | no_gravity: true, velocity: {0.0, 0.0, 0.2}}
      :ok = Valimc.TestBlocks.set({floor(x) - 1, 80, floor(z)}, 1)
      records = [record(shell, n, {x, 80.0, z}), record(mover, n + 1, {x + 1.3, 80.0, z})]
      :ok = Region.drop_items(owner, if(source_first, do: records, else: Enum.reverse(records)))
    end

    {:ok, _} = Region.step(owner, 1)

    for {n, z} <- [{702, c.z + 20.5}, {712, c.z + 40.5}] do
      moved = entry(owner, <<n::128>>)
      assert_in_delta moved.entity.x, c.edge - 8.5 + 1.3 + dx, 1.0e-7
      assert_in_delta moved.entity.z, z + 0.2, 1.0e-7
      assert moved.lived == 1
    end
  end

  test "opening lids reach sibling mobs, items and orbs in both section orders", c do
    TestScope.isolate([c.a, c.b], mob_goals: false)
    a = {c.pa, c.ea}
    b = {c.pa, c.eb}
    motion = %Valimc.Entity.ItemMotionState{no_gravity: true}

    {_, {dx, _, _}} =
      Valimc.Native.mob_oracle_body_opening(
        4,
        0.5,
        Valimc.Data.Float32.round(0.55),
        {0.0, 0.0, 0.0}
      )

    for {source, target, sign, face, base} <- [{a, b, 1, 4, 731}, {b, a, -1, 5, 751}],
        {kind, offset, half, n} <- [
          {:mob, 20.5, 0.3, base},
          {:item, 40.5, 0.125, base + 2},
          {:orb, 60.5, 0.25, base + 4}
        ] do
      z = c.z + offset + if(sign == 1, do: 0, else: 6)
      x = c.edge - sign * 0.5
      shell = body("minecraft:shulker")
      shell = %{shell | data: %{shell.data | attach_face: face, peek: 100, peek_amount: 0.5}}
      :ok = Valimc.TestBlocks.set({floor(x) - sign, 80, floor(z)}, 1)
      :ok = Region.drop_items(source, [record(shell, n, {x, 80.0, z})])
      target_x = c.edge + sign * (0.5 + half)

      target_record =
        case kind do
          :mob ->
            record(%{body("minecraft:husk") | no_gravity: true}, n + 1, {target_x, 80.0, z})

          :item ->
            %{
              kind: :item,
              uuid: <<n + 1::128>>,
              x: target_x,
              y: 80.0,
              z: z,
              motion: motion,
              stack: Valimc.Protocol.ItemStack.new("stone")
            }

          :orb ->
            %{
              kind: :orb,
              uuid: <<n + 1::128>>,
              x: target_x,
              y: 80.0,
              z: z,
              motion: motion,
              value: 1,
              count: 1,
              age: 0
            }
        end

      :ok = Region.drop_items(target, [target_record])
    end

    {:ok, _} = Region.step(a, 1)

    for {target, sign, base} <- [{b, 1, 731}, {a, -1, 751}],
        {half, n} <- [{0.3, base + 1}, {0.125, base + 3}, {0.25, base + 5}] do
      moved = entry(target, <<n::128>>)
      assert_in_delta moved.entity.x, c.edge + sign * (0.5 + half + dx), 1.0e-7
      if moved.kind == :mob, do: assert(moved.lived == 1)
      if moved.kind == :item, do: assert(moved.motion.age == 1)
      if moved.kind == :orb, do: assert(moved.age == 1)
    end
  end

  test "a mob collides with a neighboring-section shulker lid and crosses after its death", c do
    TestScope.isolate([c.a, c.b], mob_goals: false)
    a = {c.pa, c.ea}
    b = {c.pa, c.eb}
    shell = body("minecraft:shulker")
    shell = %{shell | data: %{shell.data | attach_face: 5, peek: 100, peek_amount: 1.0}}
    :ok = Region.drop_items(b, [record(shell, 621, {c.edge + 0.5, 80.0, c.z + 20.5})])
    {:ok, mover} = Body.new("minecraft:husk")
    mover = %{mover | no_gravity: true, velocity: {4.0, 0.0, 0.0}}
    :ok = Region.drop_items(a, [record(mover, 622, {c.edge - 2.0, 80.0, c.z + 20.5})])
    {:ok, _} = Region.step(a, 1)
    assert_in_delta entry(a, <<622::128>>).entity.x, c.edge - 1.3, 1.0e-7
    {:ok, 1} = Region.kill_entities(b, [<<621::128>>])

    Valimc.TestRegion.replace_section(a, fn section ->
      {:ok, {_, id, _}} = Store.find(section.entities.store, <<622::128>>)
      push = &%{&1 | velocity: {4.0, 0.0, 0.0}}
      put_in(section.entities.store, Valimc.TestBodies.replace(section.entities.store, id, push))
    end)

    {:ok, _} = Region.step(a, 1)
    assert entry(a, <<622::128>>) == nil
    assert_in_delta entry(b, <<622::128>>).entity.x, c.edge + 2.7, 1.0e-7
  end

  test "an arrow hits an open shulker lid across the section edge, but misses its closed cube",
       c do
    a = {c.pa, c.ea}
    b = {c.pa, c.eb}

    for {open, n, offset} <- [{true, 601, 20.5}, {false, 602, 40.5}] do
      body = body("minecraft:shulker")

      body = %{
        body
        | data: %{
            body.data
            | attach_face: 5,
              peek: if(open, do: 100, else: 0),
              peek_amount: if(open, do: 1.0, else: 0.0)
          }
      }

      :ok = Region.drop_items(b, [record(body, n, {c.edge + 0.5, 80.0, c.z + offset})])
      shot = %{arrow() | velocity: {0.0, 0.0, 3.0}}
      :ok = Region.drop_items(a, [record(shot, n + 10, {c.edge - 0.5, 80.5, c.z + offset - 2.0})])
    end

    {:ok, _} = Region.step(a, 1)
    assert entry(b, <<601::128>>).body.mob.living.health.value == 24.0
    assert entry(a, <<611::128>>) == nil
    assert entry(b, <<602::128>>).body.mob.living.health.value == 30.0
    assert entry(a, <<612::128>>) != nil
  end

  test "foreign dragon parts admit or reflect, clouds apply once, and one frame reloads both sides",
       c do
    a = {c.pa, c.ea}
    b = {c.pa, c.eb}

    dragons =
      for {phase, n, offset} <- [{6, 510, 20.5}, {0, 511, 44.5}] do
        at = {c.edge + 1.5, 80.0, c.z + offset}
        {phases, _} = Valimc.TestBodies.dragon_phases(phase, at, -90.0)
        flight = phases.flight
        body = body("minecraft:ender_dragon")
        body = %{body | yaw: -90.0, data: %{body.data | phase: phase, brain: phases}}

        {record(body, n, at), elem(flight.parts, 0)}
      end

    pig = put_in(body("minecraft:pig").mob.living.health.value, 6.0)

    :ok =
      Region.drop_items(
        b,
        Enum.map(dragons, &elem(&1, 0)) ++
          [record(pig, 512, {c.edge + 0.5, 80.0, c.z + 68.5})]
      )

    cloud = EffectCloud.dragon_breath(nil)

    cloud = %{
      cloud
      | data: %{
          cloud.data
          | age: 4,
            wait: 0,
            radius_per_tick: 0.0,
            effects: [{Valimc.Data.EffectTypes.id("instant_health"), 0}]
        }
    }

    {:ok, crystal} = Body.new("minecraft:end_crystal")
    :ok = Region.drop_items(b, [record(crystal, 517, {c.edge + 0.5, 80.0, c.z + 90.5})])
    harm = put_in(cloud.data.effects, [{Valimc.Data.EffectTypes.id("instant_damage"), 1}])

    shots =
      for {{_, {x, y, z}}, n} <- Enum.zip(dragons, [513, 514]),
          do: record(arrow(), n, {x - 2.0, y + 0.5, z})

    {_, {x, y, z}} = List.last(dragons)

    shots =
      shots ++
        [
          record(arrow(), 515, {x - 2.0, y + 0.5, z}),
          record(cloud, 516, {c.edge - 0.5, 80.0, c.z + 68.5}),
          record(harm, 518, {c.edge - 0.5, 80.0, c.z + 90.5})
        ]

    :ok = Region.drop_items(a, shots)
    {:ok, _} = Region.step(a, 1)
    assert entry(b, <<510::128>>).body.mob.living.health.value == 200.0
    assert entry(b, <<511::128>>).body.mob.living.health.value == 194.0
    assert entry(a, <<516::128>>).body.data.age == 5
    assert Map.has_key?(entry(a, <<516::128>>).body.data.victims, <<512::128>>)
    assert entry(b, <<512::128>>).body.mob.living.health.value == 8.0
    assert entry(b, <<517::128>>) != nil
    assert entry(a, <<518::128>>).body.data.victims == %{}
    assert entry(a, <<513::128>>).body.data.fire == 20
    assert elem(entry(a, <<513::128>>).body.velocity, 0) < 0
    assert entry(a, <<514::128>>) == nil and entry(a, <<515::128>>) == nil
    :ok = Region.flush(c.pa)
    :ok = Log.sync(c.base, {:region, :overworld, c.a})
    stripe = Log.stripe({:region, :overworld, c.a})
    {:ok, %{frames: frames}} = RegionLog.read(Log.dir(c.base, stripe))
    owners = [{:region, :overworld, c.a}, {:region, :overworld, c.b}]

    assert Enum.any?(frames, fn %{ops: ops} ->
             present = for {:frame, owner, _, _} <- ops, do: owner
             Enum.all?(owners, &(&1 in present))
           end)

    TestScope.kill(c.pa)
    Valimc.TestWait.until(fn -> Valimc.TestWorld.lookup(c.b) == nil end)
    {:ok, a} = Valimc.TestWorld.owner(c.a)
    {:ok, b} = Valimc.TestWorld.owner(c.b)
    assert entry(a, <<513::128>>).body.data.fire == 20
    assert entry(b, <<511::128>>).body.mob.living.health.value == 194.0
    assert entry(b, <<512::128>>).body.mob.living.health.value == 8.0
    # Replaying an operation at its previous revision cannot repeat a hurt.
    store = Valimc.TestRegion.section(b).entities.store
    {:ok, {_, id, revision}} = Store.find(store, <<511::128>>)
    assert {:error, :stale_item} = Store.change_entry(store, id, revision - 1, :remove)
  end

  test "an immediate foreign blast fences a worker's copied store", c do
    b = {c.pa, c.eb}
    at = {c.edge + 1.0, 80.0, c.z + 40.5}
    :ok = Region.drop_items(b, [record(body("minecraft:pig"), 530, at)])
    from = {self(), make_ref()}

    Valimc.TestRegion.replace_section(b, fn state ->
      store = state.entities.store
      pending = %{kind: :item_merge, acceptance_deadline: nil, from: from, base_store: store}

      {:ok, state} =
        Valimc.World.Section.start_job(
          state,
          :plan,
          fn ->
            receive do
              :finish -> {:write, store, {:ok, []}}
            end
          end,
          supervisor: Valimc.ItemWorkers,
          deadline: 5000,
          data: pending
        )

      state
    end)

    worker = Valimc.TestRegion.section(b).jobs.entries.plan.pid
    blast = Valimc.World.Explosion.crystal({c.edge - 1.0, 80.0, c.z + 40.5})
    send(c.pa, {:resource, c.ea, {:explode, blast}})
    Valimc.TestWait.until(fn -> entry(b, <<530::128>>).body.mob.living.health.value == 0.0 end)
    send(worker, :finish)
    ref = elem(from, 1)
    assert_receive {^ref, {:error, {:retry, :stale_item_plan}}}
    assert entry(b, <<530::128>>).body.mob.living.health.value == 0.0
    refute Valimc.World.Jobs.running?(Valimc.TestRegion.section(b).jobs, :plan)
  end

  test "a foreign crystal's explosion precedes another arrow hit in the same callback", c do
    a = {c.pa, c.ea}
    b = {c.pa, c.eb}
    {:ok, crystal} = Body.new("minecraft:end_crystal")
    zombie = body("minecraft:zombie")
    health = %{zombie.mob.living.health | maximum: 200.0, value: 200.0}

    zombie = %{
      zombie
      | mob: %{
          zombie.mob
          | living: %{zombie.mob.living | health: health},
            attributes: %{"minecraft:max_health" => %{base: 200.0, modifiers: []}}
        }
    }

    dead = put_in(body("minecraft:zombie").mob.living.health.value, 1.0)

    dead = %{
      dead
      | mob: %{
          dead.mob
          | equipment: %{mainhand: Valimc.Protocol.ItemStack.new("diamond")},
            drop_chances: %{mainhand: 2.0}
        }
    }

    :ok =
      Region.drop_items(b, [
        record(crystal, 520, {c.edge + 0.5, 80.0, c.z + 40.5}),
        record(zombie, 521, {c.edge + 1.5, 80.0, c.z + 44.5}),
        record(crystal, 524, {c.edge + 0.5, 80.0, c.z + 54.5}),
        record(dead, 526, {c.edge + 1.5, 80.0, c.z + 47.5})
      ])

    :ok =
      Region.drop_items(a, [
        record(arrow(2.0, 6.0), 522, {c.edge - 3.5, 80.5, c.z + 40.5}),
        record(arrow(25.0, 6.0), 523, {c.edge - 3.5, 80.5, c.z + 44.5}),
        record(arrow(2.0, 6.0), 525, {c.edge - 3.5, 80.5, c.z + 54.5})
      ])

    {:ok, _} = Region.step(a, 1)
    assert entry(b, <<520::128>>) == nil
    assert entry(b, <<524::128>>) == nil
    assert entry(b, <<526::128>>).body.mob.living.health.value == 0.0
    diamond = Valimc.Protocol.ItemTypes.id("diamond")

    refute Enum.any?(Valimc.TestRegion.section(b).entities.store.entries, fn
             {_, %{kind: :item, stack: %{item_id: ^diamond}}} -> true
             _ -> false
           end)

    health = entry(b, <<521::128>>).body.mob.living.health.value
    assert health > 40.0 and health < 70.0
    assert entry(a, <<522::128>>) == nil and entry(a, <<523::128>>) == nil
    assert Process.alive?(c.pa)
    :ok = Region.flush(c.pa)
  end
end
