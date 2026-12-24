defmodule Valimc.MobAiConnectionTest do
  @moduledoc """
  Mob AI live in a group (VMC-041a): a summoned zombie targets a survival
  player, walks to it and hits it; a pig follows a player holding a carrot,
  and panics when the player hits it. A blaze (VMC-043d) sets the player on
  fire with its fireballs; zombified piglins leave the player alone until it
  hits one, then all turn on it; a piglin leaves a player in a golden
  helmet alone until it hits it. A magma cube hurts the player it touches
  and splits in halves when it dies. A hoglin charges the player, hits and
  throws it.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Entity.{Body, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.Food
  alias Valimc.Protocol.{CombatPackets, ItemStack, Particles, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.TestPlayer
  alias Valimc.World.Region

  setup do
    ctx = TestPlayer.scope("MobAi", {146_000, 997}, survival: {2, false})
    # Mobs think where entities simulate.
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    TestPlayer.tick_rate(200)
    ctx
  end

  defp save(ctx, inventory, mode \\ :survival) do
    player = %{
      living: %Valimc.Living{
        freezing: %Valimc.Living.Freezing{},
        health: %Valimc.Living.Health{value: 20.0},
        air_supply: 300,
        effects: %{},
        absorption: 0.0
      },
      x: ctx.pose.x,
      y: 64.0,
      z: ctx.pose.z,
      yaw: 0.0,
      pitch: 0.0,
      game_mode: Valimc.Player.GameMode.new(mode),
      abilities: Valimc.Player.Abilities.for_mode(mode),
      motion: %Valimc.Player.Motion{},
      last_death: nil,
      food: %Food{}
    }

    TestPlayer.save(ctx, player, inventory)
  end

  defp summon(ctx, type, uuid, dx, equipment \\ %{}) do
    {:ok, body} = Body.new(type)
    body = %{body | mob: %{body.mob | equipment: Map.merge(body.mob.equipment, equipment)}}
    summon_body(ctx, body, uuid, dx)
  end

  defp summon_body(ctx, body, uuid, dx) do
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    record = Store.body_record(body, uuid, {ctx.pose.x + dx, 64.0, ctx.pose.z})
    :ok = Region.drop_items(owner, [record])
    Valimc.TestWait.until(fn -> match?({:ok, _}, Store.find(store(owner), uuid)) end)
    owner
  end

  defp store(owner), do: Valimc.TestRegion.section(owner).entities.store

  defp entry(owner, uuid), do: Valimc.TestBodies.entry(raw_entry(owner, uuid))

  defp raw_entry(owner, uuid) do
    {:ok, {_, id, _}} = Store.find(store(owner), uuid)
    store(owner).entries[id]
  end

  defp distance(owner, uuid, ctx) do
    e = entry(owner, uuid).entity
    :math.sqrt((e.x - ctx.pose.x) ** 2 + (e.z - ctx.pose.z) ** 2)
  end

  defp running?(owner, uuid, goal),
    do: Valimc.TestBodies.running?(raw_entry(owner, uuid), goal)

  # Its section has made its mind (it took a turn).
  defp thought?(owner, uuid) do
    %{native: ref, entity: %{entity_id: id}} = raw_entry(owner, uuid)
    Valimc.Native.mob_section_oracle_mind(ref, id) != nil
  end

  # `Cube.setSize(size, true)` on a fresh cube: maximum health its square,
  # speed `0.2F + 0.1F * size`, a magma cube's attack and armour, full health.
  defp sized_cube(type, size) do
    {:ok, body} = Body.new(type)
    f = &Valimc.Data.Float32.round/1

    bases =
      [
        {"minecraft:max_health", size * size * 1.0},
        {"minecraft:movement_speed", f.(f.(0.2) + f.(f.(0.1) * size))},
        {"minecraft:attack_damage", size * 1.0}
      ] ++ if(type == "minecraft:magma_cube", do: [{"minecraft:armor", size * 3.0}], else: [])

    attributes =
      Enum.reduce(bases, body.mob.attributes, fn {name, base}, attributes ->
        Map.update(attributes, name, %{base: base, modifiers: []}, &%{&1 | base: base})
      end)

    health = %{body.mob.living.health | value: size * size * 1.0, maximum: size * size * 1.0}
    mob = %{body.mob | attributes: attributes, living: %{body.mob.living | health: health}}
    %{body | mob: mob, data: %{body.data | size: size}}
  end

  test "a zombie targets the player, walks to it and hits it", ctx do
    save(ctx, %Inventory{})
    {_client, pid} = TestPlayer.login(ctx)
    uuid = <<11::128>>
    owner = summon(ctx, "minecraft:zombie", uuid, 6.0)

    # Hit at normal difficulty: a zombie's 3.
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value == 17.0 end, 30_000)
    assert Valimc.TestBodies.target(raw_entry(owner, uuid)) == {:player, ctx.uuid}
    assert distance(owner, uuid, ctx) < 2.0
  end

  # `LivingEntity.checkFallDamage` and `playBlockFallSound` (VMC-042d), packed
  # natively: the same bytes as the encoders'.
  @tag timeout: 30_000
  test "a zombie that falls near the player raises dust and is heard", ctx do
    save(ctx, %Inventory{})
    {client, _pid} = TestPlayer.login(ctx)
    {:ok, body} = Body.new("minecraft:zombie")
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {x, z} = {ctx.pose.x + 4.0, ctx.pose.z}
    :ok = Region.drop_items(owner, [Store.body_record(body, <<41::128>>, {x, 72.0, z})])

    ground = Valimc.TestBlocks.get({floor(x), 63, floor(z)})

    {_, bytes} =
      Particles.block("minecraft:block", ground, {x, 64.0, z}, {0.0, 0.0, 0.0}, 0.15, 0)

    dust = IO.iodata_to_binary(bytes)
    {body, client} = Client.await(client, :play, "level_particles", 3_000)
    # All but how many: by how far it fell before its last tick.
    size = byte_size(dust) - 2
    <<head::binary-size(^size), rest::binary>> = body
    assert head == binary_part(dust, 0, size)
    assert {count, <<0>>} = Wire.take_varint(rest)
    assert count in [70, 80]

    {sound, volume, pitch} = Valimc.Data.AiFacts.fall_sound(ground)

    {id, _} =
      CombatPackets.sound(sound, "hostile", {x, 64.0, z}, volume * 0.5, pitch * 0.75, 0)
      |> elem(1)
      |> IO.iodata_to_binary()
      |> Wire.take_varint()

    await_sound(client, id, volume * 0.5, pitch * 0.75)
  end

  defp await_sound(client, id, volume, pitch) do
    {body, client} = Client.await(client, :play, "sound", 3_000)
    {heard, rest} = Wire.take_varint(body)

    if heard == id do
      {_, <<_::96, v::float-32, p::float-32, _::64>>} = Wire.take_varint(rest)
      assert {v, p} == {volume, pitch}
    else
      await_sound(client, id, volume, pitch)
    end
  end

  test "a bare-handed husk's hit makes the player hungry", ctx do
    save(ctx, %Inventory{})
    {_client, pid} = TestPlayer.login(ctx)
    summon(ctx, "minecraft:husk", <<12::128>>, 3.0)
    hunger = Valimc.Data.EffectTypes.id("hunger")
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value < 20.0 end, 30_000)
    Valimc.TestWait.until(fn -> Map.has_key?(TestPlayer.living(pid).effects, hunger) end, 2_000)
  end

  test "a pig follows a player holding a carrot and panics when hit", ctx do
    save(ctx, %Inventory{slots: %{36 => ItemStack.new("carrot")}})
    {_client, _pid} = TestPlayer.login(ctx)
    uuid = <<12::128>>
    owner = summon(ctx, "minecraft:pig", uuid, 6.0)

    # Tempted, it stops within its 2.5 blocks.
    Valimc.TestWait.until(fn -> distance(owner, uuid, ctx) < 3.0 end, 30_000)
    assert running?(owner, uuid, "Tempt")

    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 1.0,
      attacker: %{
        uuid: ctx.uuid,
        entity_id: 1,
        player: true,
        type: "minecraft:player",
        mainhand: nil
      },
      position: {ctx.pose.x, 64.0, ctx.pose.z}
    }

    {:ok, _} = Region.hurt_entity(owner, uuid, hit)
    Valimc.TestWait.until(fn -> running?(owner, uuid, "Panic") end, 10_000)
  end

  test "a blaze's fireballs set the player on fire", ctx do
    save(ctx, %Inventory{})
    {_client, pid} = TestPlayer.login(ctx)
    uuid = <<13::128>>
    owner = summon(ctx, "minecraft:blaze", uuid, 8.0)

    # Charged for three seconds, then three small fireballs: 5 each, and fire.
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).fire_ticks > 0 end, 30_000)
    assert TestPlayer.living(pid).health.value < 20.0
    assert Valimc.TestBodies.target(raw_entry(owner, uuid)) == {:player, ctx.uuid}
  end

  test "zombified piglins turn on the player who hits one of them", ctx do
    save(ctx, %Inventory{})
    {_client, pid} = TestPlayer.login(ctx)
    [a, b] = [<<14::128>>, <<15::128>>]
    owner = summon(ctx, "minecraft:zombified_piglin", a, 5.0)
    summon(ctx, "minecraft:zombified_piglin", b, -5.0)
    Valimc.TestWait.until(fn -> thought?(owner, b) end, 10_000)
    assert Valimc.TestBodies.target(raw_entry(owner, a)) == nil

    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 1.0,
      attacker: %{
        uuid: ctx.uuid,
        entity_id: 1,
        player: true,
        type: "minecraft:player",
        mainhand: nil
      },
      position: {ctx.pose.x, 64.0, ctx.pose.z}
    }

    {:ok, _} = Region.hurt_entity(owner, a, hit)

    # Both angry; a zombified piglin's 5 lands.
    Valimc.TestWait.until(
      fn -> Valimc.TestBodies.target(raw_entry(owner, b)) == {:player, ctx.uuid} end,
      10_000
    )

    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value <= 15.0 end, 30_000)

    # The player's death ends the anger of both at once (VMC-091), not when
    # it would run out (400 ticks or more after they last saw their target).
    anger = &Valimc.TestBodies.anger(raw_entry(owner, &1))
    assert {_, {:player, _}} = anger.(a)
    time = fn -> Valimc.World.Clock.snapshot().game_time end

    # A hit each time the player's cooldown ran out.
    Valimc.TestWait.until(
      fn ->
        TestPlayer.ticks(pid, 20)
        TestPlayer.living(pid).health.value <= 0
      end,
      30_000
    )

    died = time.()
    Valimc.TestWait.until(fn -> anger.(a) == {-1, nil} and anger.(b) == {-1, nil} end, 5_000)
    assert time.() - died < 300
  end

  test "a piglin spares a player in gold until the player hits it", ctx do
    save(ctx, %Inventory{slots: %{5 => ItemStack.new("golden_helmet")}})
    {_client, pid} = TestPlayer.login(ctx)
    uuid = <<16::128>>
    sword = %{mainhand: ItemStack.new("golden_sword")}
    owner = summon(ctx, "minecraft:piglin", uuid, 4.0, sword)

    # Gold on its head: twenty ticks of sensing, and no target.
    Valimc.TestWait.until(fn -> thought?(owner, uuid) end, 10_000)
    seen = Valimc.World.Clock.snapshot().game_time
    Valimc.TestWait.until(fn -> Valimc.World.Clock.snapshot().game_time >= seen + 30 end)
    assert Valimc.TestBodies.target(raw_entry(owner, uuid)) == nil
    assert TestPlayer.living(pid).health.value == 20.0

    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 1.0,
      attacker: %{
        uuid: ctx.uuid,
        entity_id: 1,
        player: true,
        type: "minecraft:player",
        mainhand: nil
      },
      position: {ctx.pose.x, 64.0, ctx.pose.z}
    }

    {:ok, _} = Region.hurt_entity(owner, uuid, hit)

    Valimc.TestWait.until(
      fn -> Valimc.TestBodies.target(raw_entry(owner, uuid)) == {:player, ctx.uuid} end,
      10_000
    )

    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value < 20.0 end, 30_000)
  end

  test "a live pufferfish contact cannot reapply poison during a refused repeat", ctx do
    save(ctx, %Inventory{})
    {_client, pid} = TestPlayer.login(ctx)
    poison = Valimc.Data.EffectTypes.id("poison")
    {:ok, body} = Body.new("minecraft:pufferfish")

    body = %{
      body
      | no_gravity: true,
        data: %{body.data | puff: 2},
        mob: %{body.mob | no_ai: true}
    }

    owner = summon_body(ctx, body, <<31::128>>, 1.0)
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value == 17.0 end)
    assert Map.has_key?(TestPlayer.living(pid).effects, poison)
    Valimc.TestConn.replace(pid, &put_in(&1.player.living.effects, %{}))
    before = Valimc.TestRegion.section(owner).game_tick
    Valimc.TestWait.until(fn -> Valimc.TestRegion.section(owner).game_tick >= before + 3 end)
    assert TestPlayer.living(pid).health.value == 17.0
    assert TestPlayer.living(pid).effects == %{}
  end

  test "a magma cube hurts the player it touches and splits when it dies", ctx do
    save(ctx, %Inventory{})
    {_client, pid} = TestPlayer.login(ctx)
    uuid = <<18::128>>
    owner = summon_body(ctx, sized_cube("minecraft:magma_cube", 2), uuid, 3.0)

    # Its size and two: 4 at normal difficulty.
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value <= 16.0 end, 30_000)

    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 100.0,
      attacker: %{
        uuid: ctx.uuid,
        entity_id: 1,
        player: true,
        type: "minecraft:player",
        mainhand: nil
      },
      position: {ctx.pose.x, 64.0, ctx.pose.z}
    }

    {:ok, _} = Region.hurt_entity(owner, uuid, hit)

    # Removed after its death animation, it leaves two to four of size one.
    Valimc.TestWait.until(
      fn ->
        cubes =
          for {_, %{body: %{type: "minecraft:magma_cube"} = b}} <- store(owner).entries,
              do: b.data.size

        match?({:error, _}, Store.find(store(owner), uuid)) and length(cubes) in 2..4 and
          Enum.all?(cubes, &(&1 == 1))
      end,
      10_000
    )
  end

  test "a ghast charges and its fireball hurts the player", ctx do
    save(ctx, %Inventory{})
    {_client, pid} = TestPlayer.login(ctx)
    owner = summon(ctx, "minecraft:ghast", <<17::128>>, 10.0)

    # A second's charge, then a large fireball: its hit and blast.
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value < 20.0 end, 30_000)
    assert Valimc.TestBodies.target(raw_entry(owner, <<17::128>>)) == {:player, ctx.uuid}
  end

  test "a brush takes a scute off an armadillo; a sprinting player makes it roll up", ctx do
    save(ctx, %Inventory{slots: %{36 => ItemStack.new("brush")}})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, body} = Body.new("minecraft:armadillo")
    uuid = <<43::128>>
    owner = summon_body(ctx, body, uuid, 2.0)
    id = raw_entry(owner, uuid).entity.entity_id

    state = fn -> entry(owner, uuid).body.data.state end
    assert state.() == 0

    Client.send_packet(client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])

    Valimc.TestWait.until(fn ->
      TestPlayer.state(pid).inventory.slots[36].components["minecraft:damage"] == 16
    end)

    scute = ItemStack.new("armadillo_scute").item_id

    # On the ground or, by then, in the player's inventory.
    Valimc.TestWait.until(fn ->
      Enum.any?(store(owner).entries, &match?({_, %{stack: %{item_id: ^scute}}}, &1)) or
        Enum.any?(TestPlayer.state(pid).inventory.slots, &match?({_, %{item_id: ^scute}}, &1))
    end)

    sprint = fn on ->
      Client.send_packet(client, :play, "player_command", [
        Wire.varint(0),
        Wire.varint(if(on, do: 1, else: 2)),
        Wire.varint(0)
      ])
    end

    sprint.(true)
    Valimc.TestWait.until(fn -> state.() == 2 end)
    sprint.(false)
    Valimc.TestWait.until(fn -> state.() == 0 end)
  end

  test "a goat gives milk, and rams a player who stands still", ctx do
    save(ctx, %Inventory{slots: %{36 => ItemStack.new("bucket")}})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, body} = Body.new("minecraft:goat")
    # Its first ram is due after a hundred ticks, its first jump long after.
    memories = %{ram_cooldown_ticks: {100, :never}, long_jump_cooling_down: {9_999, :never}}

    goat = fn uuid ->
      ai = %{random: Valimc.Data.JavaRandom.new(5), memories: memories}
      summon_body(ctx, %{body | mob: %{body.mob | ai: ai}}, uuid, 2.0)
    end

    uuid = <<44::128>>
    owner = goat.(uuid)
    id = raw_entry(owner, uuid).entity.entity_id

    Client.send_packet(client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])
    milk = ItemStack.new("milk_bucket")
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[36] == milk end)

    # A goat that gets nowhere to charge from waits half a minute: another
    # tries.
    tries = System.monotonic_time(:millisecond)

    Valimc.TestWait.until(
      fn ->
        n = div(System.monotonic_time(:millisecond) - tries, 7_000)

        if n > 0 and Process.put({:goat, n}, true) == nil,
          do: goat.(<<44::64, n::64>>)

        TestPlayer.living(pid).health.value < 20.0
      end,
      40_000
    )

    # An adult's two halves of a heart, and a push.
    assert TestPlayer.living(pid).health.value == 18.0
    {_push, _} = Client.await(client, :play, "set_entity_motion")
    # It angers no one and has its next ram to wait for.
    assert Valimc.TestBodies.target(raw_entry(owner, uuid)) == nil
  end

  # `leash_all_frog_variants` (VMC-052c) reads the variant a frog shows.
  test "a lead on a cold frog counts for the frog squad", ctx do
    save(ctx, %Inventory{slots: %{36 => ItemStack.new("lead")}})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, body} = Body.new("minecraft:frog")
    uuid = <<45::128>>
    owner = summon_body(ctx, put_in(body.data.variant, "minecraft:cold"), uuid, 2.0)
    id = raw_entry(owner, uuid).entity.entity_id
    Client.send_packet(client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])

    Valimc.TestWait.until(fn ->
      TestPlayer.tick(pid)

      TestPlayer.state(pid).advancements
      |> Valimc.Player.Advancements.Progress.criteria(
        "minecraft:husbandry/leash_all_frog_variants"
      )
      |> Map.keys() == ["minecraft:cold"]
    end)
  end

  test "two sniffers fed torchflower seeds leave an egg, not a child", ctx do
    save(ctx, %Inventory{slots: %{36 => ItemStack.new("torchflower_seeds", 2)}})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, body} = Body.new("minecraft:sniffer")
    owner = summon_body(ctx, body, <<48::128>>, 2.5)
    summon_body(ctx, body, <<49::128>>, -2.5)

    for uuid <- [<<48::128>>, <<49::128>>] do
      id = raw_entry(owner, uuid).entity.entity_id
      Client.send_packet(client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])
    end

    Valimc.TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[36] == nil end)
    egg = ItemStack.new("sniffer_egg").item_id

    Valimc.TestWait.until(fn ->
      Enum.any?(store(owner).entries, &match?({_, %{stack: %{item_id: ^egg}}}, &1)) or
        Enum.any?(TestPlayer.state(pid).inventory.slots, &match?({_, %{item_id: ^egg}}, &1))
    end)

    assert Enum.count(store(owner).entries, fn {_, e} -> e.kind == :mob end) == 2
    assert entry(owner, <<48::128>>).body.data.age > 0
  end

  # VMC-043n1. Immune ones: these stand in the Overworld.
  test "two hoglins fed crimson fungus have a child", ctx do
    save(ctx, %Inventory{slots: %{36 => ItemStack.new("crimson_fungus", 2)}}, :creative)
    {client, _pid} = TestPlayer.login(ctx)
    {:ok, body} = Body.new("minecraft:hoglin")
    body = %{body | data: %{body.data | immune: true}}
    owner = summon_body(ctx, body, <<50::128>>, 2.5)
    summon_body(ctx, body, <<51::128>>, -2.5)

    for uuid <- [<<50::128>>, <<51::128>>] do
      id = raw_entry(owner, uuid).entity.entity_id
      Client.send_packet(client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])
    end

    young = fn ->
      for {_, %{kind: :mob, entity: e}} <- store(owner).entries,
          e.uuid not in [<<50::128>>, <<51::128>>],
          do: entry(owner, e.uuid).body
    end

    Valimc.TestWait.until(fn -> young.() != [] end, 20_000)
    assert [%{type: "minecraft:hoglin", data: %{age: age}, mob: %{persistent: true}}] = young.()
    assert age < 0
    assert entry(owner, <<50::128>>).body.data.age > 0
  end

  # VMC-043n1.
  test "a piglin outside the Nether becomes a zombified one with its sword", ctx do
    save(ctx, %Inventory{slots: %{}}, :creative)
    {_client, _pid} = TestPlayer.login(ctx)
    {:ok, body} = Body.new("minecraft:piglin")
    sword = ItemStack.new("golden_sword")
    mob = %{body.mob | equipment: Map.put(body.mob.equipment, :mainhand, sword)}
    [_ | rest] = body.data.inventory

    data = %{
      body.data
      | time_in_overworld: 200,
        inventory: [ItemStack.new("gold_nugget", 5) | rest]
    }

    owner = summon_body(ctx, %{body | mob: mob, data: data}, <<52::128>>, 6.0)

    turned = fn ->
      for {_, %{kind: :mob, body: %{type: "minecraft:zombified_piglin"}} = found} <-
            store(owner).entries,
          body = Valimc.TestBodies.entry(found).body,
          do: body
    end

    Valimc.TestWait.until(fn -> turned.() != [] end, 20_000)
    assert [%{mob: mob}] = turned.()
    assert mob.equipment[:mainhand].item_id == sword.item_id
    assert is_map_key(mob.living.effects, Valimc.Data.EffectTypes.id("nausea"))
    assert Store.find(store(owner), <<52::128>>) == {:error, :missing_item}
    nugget = ItemStack.new("gold_nugget").item_id
    dropped = &match?({_, %{stack: %{item_id: ^nugget, count: 5}}}, &1)
    assert Enum.any?(store(owner).entries, dropped)

    # A baby stays one.
    young = %{body.data | time_in_overworld: 200, baby: true}
    ^owner = summon_body(ctx, %{body | data: young}, <<53::128>>, 6.0)
    Valimc.TestWait.until(fn -> Enum.any?(turned.(), & &1.data.baby) end, 20_000)
  end

  # VMC-043l2.
  test "an allay takes one item from the hand and gives it back to an empty one", ctx do
    save(ctx, %Inventory{slots: %{36 => ItemStack.new("cookie", 3)}})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, body} = Body.new("minecraft:allay")
    owner = summon_body(ctx, body, <<50::128>>, 2.0)

    use = fn ->
      id = raw_entry(owner, <<50::128>>).entity.entity_id
      Client.send_packet(client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])
    end

    held = fn -> entry(owner, <<50::128>>).body.mob.equipment[:mainhand] end
    count = fn slot -> with %{count: n} <- TestPlayer.state(pid).inventory.slots[slot], do: n end

    use.()
    Valimc.TestWait.until(fn -> count.(36) == 2 end)
    assert held.().count == 1
    assert entry(owner, <<50::128>>).body.data.liked == TestPlayer.state(pid).player.uuid

    Client.send_packet(client, :play, "set_carried_item", <<1::16>>)
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).inventory.selected == 1 end)
    use.()
    Valimc.TestWait.until(fn -> count.(36) == 3 end)
    assert held.() == nil
    assert entry(owner, <<50::128>>).body.data.liked == nil
  end

  # VMC-043j1.
  test "a bee stings the player who hits it, once, and poisons", ctx do
    save(ctx, %Inventory{})
    {_client, pid} = TestPlayer.login(ctx)
    [a, b] = [<<51::128>>, <<52::128>>]
    owner = summon(ctx, "minecraft:bee", a, 4.0)
    summon(ctx, "minecraft:bee", b, -4.0)
    Valimc.TestWait.until(fn -> thought?(owner, b) end, 10_000)

    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 1.0,
      attacker: %{
        uuid: ctx.uuid,
        entity_id: 1,
        player: true,
        type: "minecraft:player",
        mainhand: nil
      },
      position: {ctx.pose.x, 64.0, ctx.pose.z}
    }

    {:ok, _} = Region.hurt_entity(owner, a, hit)

    # Both turn on the player; each has one sting.
    stung = fn uuid -> entry(owner, uuid).body.data.stung end
    Valimc.TestWait.until(fn -> stung.(a) or stung.(b) end, 30_000)
    # The client that would run the player's hurt cooldown is not there.
    Valimc.TestConn.replace(pid, &put_in(&1.player.living.health.cooldown, 0))
    Valimc.TestWait.until(fn -> stung.(a) and stung.(b) end, 30_000)
    living = TestPlayer.living(pid)
    assert living.health.value < 20.0
    assert is_map_key(living.effects, Valimc.Data.EffectTypes.id("poison"))

    for uuid <- [a, b],
        do: assert(%{anger_end: -1, angry_at: nil} = entry(owner, uuid).body.data)
  end
end
