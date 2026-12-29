defmodule Valimc.CombatConnectionTest do
  @moduledoc """
  Melee through a connection (VMC-037n): a player's full-strength sword hits
  kill a summoned zombie, which drops its loot and experience; a zombie's hits
  on an armoured player deal the armor's share, knock the player back, and a
  raised shield blocks them.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Entity.{Body, Store}
  alias Valimc.Living.Damage
  alias Valimc.Menus.Inventory
  alias Valimc.Player.Food
  alias Valimc.Protocol.{ItemStack, ItemTypes, Packets, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.TestPlayer
  alias Valimc.World.Region

  setup do
    ctx = TestPlayer.scope("Combat", {143_000, 993}, survival: {2, false})
    # Bodies age (their hurt cooldown runs) where items simulate.
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    TestPlayer.night()
    ctx
  end

  defp save(ctx, yaw, inventory) do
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
      yaw: yaw,
      pitch: 0.0,
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      last_death: nil,
      food: %Food{}
    }

    TestPlayer.save(ctx, player, inventory)
  end

  # A zombie two blocks east of the player (or `dx` east, `dz` south),
  # facing west at it; without goals unless `ai`.
  defp summon(ctx, uuid, dx \\ 2.0, dz \\ 0.0, ai \\ false) do
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, body} = Body.new("minecraft:zombie")
    # No goals: the test moves it alone (VMC-041a).
    body = put_in(body.mob.no_ai, not ai)
    at = {ctx.pose.x + dx, 64.0, ctx.pose.z + dz}
    record = Store.body_record(%{body | yaw: 90.0}, uuid, at)
    :ok = Region.drop_items(owner, [record])

    Valimc.TestWait.until(fn ->
      match?({:ok, _}, Store.find(store(owner), uuid)) and
        Enum.any?(Valimc.World.bodies(:overworld), &(elem(&1, 1).uuid == uuid))
    end)

    owner
  end

  defp store(owner), do: Valimc.TestRegion.section(owner).entities.store

  defp body(owner, uuid) do
    {:ok, {_, id, _}} = Store.find(store(owner), uuid)
    {id, Valimc.TestBodies.entry(store(owner).entries[id])}
  end

  test "full-strength sword hits kill a zombie, which drops its loot and experience", ctx do
    save(ctx, -90.0, %Inventory{slots: %{36 => ItemStack.new("diamond_sword")}})
    {client, pid} = TestPlayer.login(ctx)
    uuid = <<5::128>>
    owner = summon(ctx, uuid)
    {id, _} = body(owner, uuid)
    # The client tracks the zombie before it attacks it.
    {_, client} = Client.await(client, :play, "add_entity")
    {:ok, dealt} = Damage.armor_absorb(7.0, 2.0, 0.0)

    hit = fn ->
      # The zombie's hurt cooldown runs on its group's ticks; a sword charges in
      # 12.5 of the player's (the first tick after login starts the count over
      # for the newly held sword).
      Valimc.TestWait.until(fn ->
        elem(body(owner, uuid), 1).body.mob.living.health.cooldown <= 10
      end)

      before = elem(body(owner, uuid), 1).body.mob.living.health.value
      TestPlayer.ticks(pid, 14)
      Client.send_packet(client, :play, "attack", Wire.varint(id))
      Client.send_packet(client, :play, "punch", <<>>)
      # Landed, and the swing after it started the strength over.
      Valimc.TestWait.until(fn ->
        elem(body(owner, uuid), 1).body.mob.living.health.value < before and
          TestPlayer.state(pid).attack.ticker == 0
      end)
    end

    hit.()
    expected = Valimc.Data.Float32.round(20.0 - dealt)

    Valimc.TestWait.until(fn ->
      elem(body(owner, uuid), 1).body.mob.living.health.value == expected
    end)

    {payload, client} = Client.await(client, :play, "damage_event")
    me = TestPlayer.state(pid).player.entity_id
    {_, event} = Packets.damage_event(id, :player_attack, me, me)
    assert payload == IO.iodata_to_binary(event)

    hit.()
    hit.()

    # Its 5 experience: in orbs, or already picked up by the player beside it.
    Valimc.TestWait.until(fn ->
      orbs = for %{kind: :orb} = e <- Map.values(store(owner).entries), do: e.value * e.count
      Enum.sum(orbs) + TestPlayer.state(pid).player.progression.experience.total == 5
    end)

    refute Body.alive?(elem(body(owner, uuid), 1).body)
    # The sword wore by one point a hit.
    assert TestPlayer.state(pid).inventory.slots[36].components["minecraft:damage"] == 3
    _ = client
  end

  test "a kill counts for the player, its team's criteria, and takes the mob off its team",
       ctx do
    alias Valimc.World.Scoreboard
    save(ctx, -90.0, %Inventory{slots: %{36 => ItemStack.new("diamond_sword")}})
    {client, pid} = TestPlayer.login(ctx)
    uuid = <<6::32, System.unique_integer([:positive])::96>>
    member = Valimc.Data.UUID.to_string(uuid)
    text = Valimc.Text.literal(ctx.name)
    [all, reds, team] = for part <- ~w(all red team), do: "#{ctx.name}_#{part}"

    {:ok, _} = Scoreboard.run(:add_objective, [all, "totalKillCount", text])
    {:ok, _} = Scoreboard.run(:add_objective, [reds, "teamkill.red", text])
    {:ok, _} = Scoreboard.run(:add_team, [team, text])
    {:ok, _} = Scoreboard.run(:modify_team, [team, :color, "red"])
    {:ok, _} = Scoreboard.run(:join_team, [team, [member]])

    on_exit(fn ->
      for name <- [all, reds], do: Scoreboard.run(:remove_objective, [name])
      Scoreboard.run(:remove_team, [team])
    end)

    owner = summon(ctx, uuid)
    {id, _} = body(owner, uuid)
    {_, client} = Client.await(client, :play, "add_entity")

    Valimc.TestWait.until(
      fn ->
        TestPlayer.ticks(pid, 14)
        Client.send_packet(client, :play, "attack", Wire.varint(id))
        Client.send_packet(client, :play, "punch", <<>>)
        match?(%{value: 1}, Scoreboard.score(ctx.name, all))
      end,
      20_000
    )

    assert %{value: 1} = Scoreboard.score(ctx.name, reds)
    # A dead body stays for its twenty ticks, then its holder is forgotten.
    Valimc.TestWait.until(fn -> Scoreboard.team_of(member) == nil end)
  end

  test "only a creative player hurts what is Invulnerable (VMC-060b1)", ctx do
    save(ctx, -90.0, %Inventory{slots: %{36 => ItemStack.new("diamond_sword")}})
    {client, pid} = TestPlayer.login(ctx)
    uuid = <<6::128>>
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, body} = Body.new("minecraft:zombie")
    body = %{put_in(body.mob.no_ai, true) | preserved: "{Invulnerable:1b}"}
    at = {ctx.pose.x + 2.0, 64.0, ctx.pose.z}
    :ok = Region.drop_items(owner, [Store.body_record(body, uuid, at)])
    {_, client} = Client.await(client, :play, "add_entity")
    {id, _} = body(owner, uuid)

    strike = fn ->
      TestPlayer.ticks(pid, 14)
      Client.send_packet(client, :play, "attack", Wire.varint(id))
      Client.send_packet(client, :play, "punch", <<>>)
      Valimc.TestWait.until(fn -> TestPlayer.state(pid).attack.ticker == 0 end)
      TestPlayer.ticks(pid, 1)
    end

    strike.()
    assert health(owner, uuid) == 20.0

    Valimc.TestConn.replace(
      pid,
      &put_in(&1.player.game_mode, Valimc.Player.GameMode.new(:creative))
    )

    strike.()
    assert health(owner, uuid) < 20.0
  end

  test "zero attack speed from high Mining Fatigue remains a weak attack without closing the connection",
       ctx do
    save(ctx, -90.0, %Inventory{slots: %{36 => ItemStack.new("diamond_sword")}})
    {client, pid} = TestPlayer.login(ctx)
    uuid = <<861::128>>
    owner = summon(ctx, uuid)
    {id, _} = body(owner, uuid)
    {_entity, client} = Client.await(client, :play, "add_entity")
    fatigue = Valimc.Data.EffectTypes.id("mining_fatigue")

    :ok =
      Valimc.TestConn.call(pid, fn state ->
        {:ok, _, next} =
          Valimc.Player.Vitals.apply_effect(state, fatigue, [{-1, 9, false, true, true}])

        {:reply, :ok, next}
      end)

    Client.send_packet(client, :play, "attack", Wire.varint(id))

    Valimc.TestWait.until(fn ->
      elem(body(owner, uuid), 1).body.mob.living.health.value < 20.0
    end)

    assert elem(body(owner, uuid), 1).body.mob.living.health.value > 18.0
    assert Process.alive?(pid)
    assert Valimc.Living.Melee.strength(1000, 0.0) == 0.0
  end

  test "punching a bullet sends native break feedback and leaves the connection alive", ctx do
    save(ctx, -90.0, Inventory.new())
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, bullet} = Body.new("minecraft:shulker_bullet")
    bullet = %{bullet | no_gravity: true}
    at = {ctx.pose.x + 2.0, 65.0, ctx.pose.z}
    uuid = <<860::128>>
    :ok = Region.drop_items(owner, [Store.body_record(bullet, uuid, at)])
    {id, _} = body(owner, uuid)
    {_entity, client} = Client.await(client, :play, "add_entity")
    Client.send_packet(client, :play, "attack", Wire.varint(id))

    {_, expected} =
      Valimc.Protocol.CombatPackets.sound(
        "minecraft:entity.shulker_bullet.hurt",
        "hostile",
        at,
        1.0,
        1.0,
        0
      )

    {sound, _} = Wire.take_varint(IO.iodata_to_binary(expected))

    {payload, client} =
      Enum.reduce_while(1..8, {nil, client}, fn _, {_, client} ->
        {payload, client} = Client.await(client, :play, "sound")
        {event, _} = Wire.take_varint(payload)
        if event == sound, do: {:halt, {payload, client}}, else: {:cont, {nil, client}}
      end)

    assert payload != nil

    assert binary_part(payload, 0, byte_size(payload) - 8) ==
             binary_part(IO.iodata_to_binary(expected), 0, byte_size(payload) - 8)

    {particles, _client} = Client.await(client, :play, "level_particles")

    {_, expected} =
      Valimc.Protocol.CombatPackets.particles("minecraft:crit", at, {0.2, 0.2, 0.2}, 0.0, 15)

    assert particles == IO.iodata_to_binary(expected)
    assert Process.alive?(pid)
    assert {:error, _} = Store.find(store(owner), uuid)
    assert {:error, :missing_item} = Region.hurt_entity(owner, uuid, %{amount: 1.0})
  end

  # A shulker's peek set in its section.
  defp peek(owner, uuid, peek) do
    Valimc.TestRegion.replace_section(owner, fn section ->
      {:ok, {_, id, _}} = Store.find(section.entities.store, uuid)
      %{native: ref} = section.entities.store.entries[id]
      {:ok, {_, events, {position, row}}} = Valimc.Native.mob_section_data(ref, id, :peek, peek)
      store = Store.native_change(section.entities.store, id, position, row, events)
      put_in(section.entities.store, store)
    end)
  end

  test "the hosted session follows an opening lid and closing does not pull it back", ctx do
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key),
      region_ticks: :manual,
      regionizer: false
    )

    TestPlayer.save(ctx, Map.put(ctx.pose, :y, 65.0), Inventory.new())
    {_client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    :ok = Valimc.TestScope.simulate(owner, ctx.key)
    {:ok, shell} = Body.new("minecraft:shulker")
    shell = %{shell | mob: %{shell.mob | no_ai: true}, data: %{shell.data | peek: 100}}
    uuid = <<850::128>>

    :ok =
      Region.drop_items(owner, [Store.body_record(shell, uuid, {ctx.pose.x, 64.0, ctx.pose.z})])

    {_, {_, dy, _}} =
      Valimc.Native.mob_oracle_body_opening(
        0,
        0.0,
        Valimc.Data.Float32.round(0.05),
        {ctx.pose.x, 64.0, ctx.pose.z}
      )

    assert {:ok, _} = Region.step(owner, 1)
    assert_in_delta TestPlayer.state(pid).player.y, 65.0 + dy, 1.0e-9

    # Its lid closes, in its section.
    peek(owner, uuid, 0)

    assert {:ok, _} = Region.step(owner, 1)
    assert_in_delta TestPlayer.state(pid).player.y, 65.0 + dy, 1.0e-9

    Valimc.TestConn.replace(pid, fn s ->
      %{
        s
        | player: %{
            s.player
            | game_mode: Valimc.Player.GameMode.new(:spectator),
              abilities: Valimc.Player.Abilities.for_mode(:spectator)
          }
      }
    end)

    peek(owner, uuid, 100)

    assert {:ok, _} = Region.step(owner, 1)
    assert_in_delta TestPlayer.state(pid).player.y, 65.0 + dy, 1.0e-9
  end

  test "attack reach includes the open shulker lid beyond its closed cube", ctx do
    save(ctx, 0.0, %Inventory{})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, base} = Body.new("minecraft:shulker")
    base = put_in(base.mob.no_ai, true)

    # Each on the wall behind it, a block apart: one without a face, or in
    # another's cell, teleports on its first tick. In the middle of its cell, as
    # they stand: one that touches the wall suffocates.
    for {open, n, dz} <- [{true, 41, 0}, {false, 42, 1}] do
      wall = {floor(ctx.pose.x + 7.0) + 1, 64, floor(ctx.pose.z) + dz}
      :ok = Valimc.TestBlocks.set(wall, Valimc.Data.Blocks.default_state("stone"))

      body = %{
        base
        | data: %{
            base.data
            | attach_face: 5,
              peek: if(open, do: 100, else: 0),
              peek_amount: if(open, do: 1.0, else: 0.0)
          }
      }

      :ok =
        Region.drop_items(owner, [
          Store.body_record(body, <<n::128>>, {ctx.pose.x + 7.0, 64.0, ctx.pose.z + dz})
        ])
    end

    Valimc.TestWait.until(fn ->
      views = Valimc.World.bodies(:overworld)

      Enum.all?([<<41::128>>, <<42::128>>], fn uuid ->
        Enum.any?(views, &(elem(&1, 1).uuid == uuid))
      end)
    end)

    {open, _} = body(owner, <<41::128>>)
    {closed, _} = body(owner, <<42::128>>)
    TestPlayer.ticks(pid, 22)
    Client.send_packet(client, :play, "attack", Wire.varint(closed))
    _ = Client.barrier(client)
    assert elem(body(owner, <<42::128>>), 1).body.mob.living.health.value == 30.0
    Client.send_packet(client, :play, "attack", Wire.varint(open))

    Valimc.TestWait.until(fn ->
      elem(body(owner, <<41::128>>), 1).body.mob.living.health.value < 30.0
    end)
  end

  test "a guardian retaliates even when its hurt window refuses the next hit", ctx do
    save(ctx, 0.0, %Inventory{})
    {_client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, body} = Body.new("minecraft:guardian")
    body = %{body | no_gravity: true, mob: %{body.mob | no_ai: true}}
    uuid = <<34::128>>
    record = Store.body_record(body, uuid, {ctx.pose.x + 2.0, 64.0, ctx.pose.z})
    :ok = Region.drop_items(owner, [record])

    # Its mind made in its section.
    Valimc.TestWait.until(fn ->
      case Store.find(store(owner), uuid) do
        {:ok, {_, id, _}} ->
          %{native: ref} = store(owner).entries[id]
          Valimc.Native.mob_section_oracle_mind(ref, id) != nil

        _ ->
          false
      end
    end)

    player = %{
      uuid: ctx.uuid,
      entity_id: 1,
      player: true,
      type: "minecraft:player",
      mainhand: nil
    }

    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 1.0,
      attacker: player,
      direct: player,
      position: {ctx.pose.x, 64.0, ctx.pose.z}
    }

    assert {:ok, %{hurt: true, health: 29.0}} = Region.hurt_entity(owner, uuid, hit)
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value == 18.0 end)

    # Pin the two independent damage windows in this headless regression.
    Valimc.TestConn.replace(pid, &put_in(&1.player.living.health.cooldown, 0))

    Valimc.TestRegion.replace_section(owner, fn section ->
      {:ok, {_, id, _}} = Store.find(section.entities.store, uuid)
      store = Valimc.TestBodies.set(section.entities.store, id, {:cooldown, 20})
      put_in(section.entities.store, store)
    end)

    assert {:ok, %{hurt: false}} = Region.hurt_entity(owner, uuid, hit)
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value == 16.0 end)
    {:ok, {_, id, _}} = Store.find(store(owner), uuid)
    assert Valimc.TestBodies.body(store(owner).entries[id]).mob.living.health.value == 29.0
  end

  test "pufferfish post-hit poison and sting follow damage admission, shields and immunity",
       ctx do
    save(ctx, -90.0, %Inventory{slots: %{45 => ItemStack.new("shield")}})
    {client, pid} = TestPlayer.login(ctx)
    poison = Valimc.Data.EffectTypes.id("poison")

    fish = %{
      uuid: <<32::128>>,
      entity_id: 999,
      player: false,
      type: "minecraft:pufferfish",
      mainhand: nil
    }

    hit = %{
      source: Valimc.Living.DamageSource.new(:mob_attack),
      amount: 3.0,
      attacker: fish,
      direct: fish,
      position: {ctx.pose.x + 2.0, 64.0, ctx.pose.z},
      taken_actions: [:puffer_sting, {:add, poison, [{120, 0, false, true, true}]}]
    }

    # A packet barrier from the actual session lets refused-hit assertions
    # account for every preceding sting without a timed socket poll.
    drain = fn client ->
      marker = <<12, 77.0::float-32>>

      Valimc.TestConn.replace(pid, fn s ->
        Valimc.Protocol.Codec.send_packets(s, [Packets.packet("game_event", marker)])
        s
      end)

      Enum.reduce_while(1..5000, {client, 0}, fn _, {client, count} ->
        {id, body, client} = Client.read(client)
        name = Valimc.Protocol.Data.name(:play, :clientbound, id)

        cond do
          name == "game_event" and body == marker -> {:halt, {client, count}}
          name == "game_event" and body == <<9, 0.0::float-32>> -> {:cont, {client, count + 1}}
          true -> {:cont, {Client.auto_reply(client, :play, name, body), count}}
        end
      end)
    end

    send(pid, {:hurt, hit})
    {client, 1} = drain.(client)
    assert TestPlayer.living(pid).health.value == 17.0
    assert Map.has_key?(TestPlayer.living(pid).effects, poison)

    # The same hit in the hurt window cannot restore poison after removal.
    Valimc.TestConn.replace(pid, &put_in(&1.player.living.effects, %{}))
    send(pid, {:hurt, hit})
    {client, 0} = drain.(client)
    assert TestPlayer.living(pid).effects == %{}
    assert TestPlayer.living(pid).health.value == 17.0

    Client.send_packet(client, :play, "use_item", [
      Wire.varint(1),
      Wire.varint(1),
      <<-90.0::float-32, 0.0::float-32>>
    ])

    Valimc.TestWait.until(fn -> match?(%{blocking: true}, TestPlayer.state(pid).active_use) end)
    TestPlayer.ticks(pid, 6)
    Valimc.TestConn.replace(pid, &put_in(&1.player.living.health.cooldown, 0))
    send(pid, {:hurt, hit})
    {client, 0} = drain.(client)
    assert TestPlayer.state(pid).inventory.slots[45].components["minecraft:damage"] == 4
    assert TestPlayer.living(pid).health.value == 17.0
    assert TestPlayer.living(pid).effects == %{}

    Valimc.TestConn.replace(pid, fn s ->
      s = put_in(s.player.abilities.invulnerable, true)
      %{s | active_use: nil}
    end)

    send(pid, {:hurt, hit})
    {client, 0} = drain.(client)
    assert TestPlayer.living(pid).effects == %{}

    Valimc.TestConn.replace(pid, fn s ->
      s = put_in(s.player.abilities.invulnerable, false)
      put_in(s.player.living.health, %{s.player.living.health | value: 0.5, cooldown: 0})
    end)

    send(pid, {:hurt, hit})
    {_client, 1} = drain.(client)
    assert TestPlayer.state(pid).life_stage == :dead
  end

  test "a zombie's hits go through armor and knock the player back; a raised shield blocks them",
       ctx do
    inventory = %Inventory{
      slots: %{6 => ItemStack.new("iron_chestplate"), 45 => ItemStack.new("shield")}
    }

    save(ctx, -90.0, inventory)
    {client, pid} = TestPlayer.login(ctx)
    uuid = <<6::128>>
    owner = summon(ctx, uuid)

    attack = fn ->
      Valimc.TestRegion.replace_section(owner, fn section ->
        :ok = Valimc.World.Section.Shots.mob_attack(section, uuid, ctx.uuid)
        section
      end)
    end

    attack.()
    # A zombie's 3 at normal difficulty, through an iron chestplate's 6 armor.
    {:ok, dealt} = Damage.armor_absorb(3.0, 6.0, 0.0)
    expected = Valimc.Data.Float32.round(20.0 - dealt)
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value == expected end)
    {_, client} = Client.await(client, :play, "set_entity_motion")

    # Raised for the shield's block delay, facing the zombie.
    TestPlayer.ticks(pid, 20)

    Client.send_packet(
      client,
      :play,
      "use_item",
      IO.iodata_to_binary([Wire.varint(1), Wire.varint(1), <<-90.0::float-32, 0::float-32>>])
    )

    Valimc.TestWait.until(fn -> match?(%{blocking: true}, TestPlayer.state(pid).active_use) end)
    TestPlayer.ticks(pid, 6)
    attack.()

    Valimc.TestWait.until(fn ->
      shield = TestPlayer.state(pid).inventory.slots[45]
      shield.components["minecraft:damage"] == 4
    end)

    assert TestPlayer.living(pid).health.value == expected
    # A contact hit has no prebuilt killer label (a pufferfish's sting).
    Valimc.TestConn.replace(pid, fn s ->
      health = %{s.player.living.health | value: 0.5, cooldown: 0}
      s = put_in(s.player.living.health, health)
      %{s | active_use: nil}
    end)

    fish = %{
      uuid: <<8::128>>,
      entity_id: 999,
      player: false,
      type: "minecraft:pufferfish",
      mainhand: nil
    }

    send(
      pid,
      {:hurt,
       %{
         source: Valimc.Living.DamageSource.new(:mob_attack),
         amount: 6.0,
         attacker: fish,
         direct: fish
       }}
    )

    {death, client} = Client.await(client, :play, "player_combat_kill")
    assert :binary.match(death, "entity.minecraft.pufferfish") != :nomatch
    _ = Client.barrier(client)
    assert TestPlayer.living(pid).health.value == 0.0
  end

  test "a Fire Aspect sword sets a zombie alight; Thorns hurts the zombie hitting back (VMC-037q)",
       ctx do
    sword = %{
      ItemStack.new("diamond_sword")
      | components: %{"minecraft:enchantments" => %{"minecraft:fire_aspect" => 2}}
    }

    # Thorns past its maximum level always answers (a chance of 1.5).
    chestplate = %{
      ItemStack.new("iron_chestplate")
      | components: %{"minecraft:enchantments" => %{"minecraft:thorns" => 10}}
    }

    save(ctx, -90.0, %Inventory{slots: %{36 => sword, 6 => chestplate}})
    {client, pid} = TestPlayer.login(ctx)
    uuid = <<9::128>>
    owner = summon(ctx, uuid)
    {id, _} = body(owner, uuid)
    {_, client} = Client.await(client, :play, "add_entity")

    TestPlayer.ticks(pid, 14)
    Client.send_packet(client, :play, "attack", Wire.varint(id))

    # Fire Aspect II: eight seconds (I gives four; the tick may go on before the look).
    Valimc.TestWait.until(fn -> elem(body(owner, uuid), 1).body.mob.living.fire_ticks > 80 end)
    health = elem(body(owner, uuid), 1).body.mob.living.health.value

    Valimc.TestWait.until(fn ->
      elem(body(owner, uuid), 1).body.mob.living.health.cooldown <= 0
    end)

    Valimc.TestRegion.replace_section(owner, fn section ->
      :ok = Valimc.World.Section.Shots.mob_attack(section, uuid, ctx.uuid)
      section
    end)

    # The zombie takes 1 to 5 thorns damage; the chestplate wears by 2 and
    # by the zombie's hit.
    Valimc.TestWait.until(fn ->
      elem(body(owner, uuid), 1).body.mob.living.health.value < health
    end)

    assert TestPlayer.state(pid).inventory.slots[6].components["minecraft:damage"] >= 2
    _ = client
  end

  test "a mace swung after a two-block fall smashes for its bonus and stops the fall (VMC-037q)",
       ctx do
    mace = %{
      ItemStack.new("mace")
      | components: %{"minecraft:enchantments" => %{"minecraft:density" => 1}}
    }

    save(ctx, -90.0, %Inventory{slots: %{36 => mace}})
    {client, pid} = TestPlayer.login(ctx)
    uuid = <<11::128>>
    owner = summon(ctx, uuid)
    {id, _} = body(owner, uuid)
    {_, client} = Client.await(client, :play, "add_entity")
    # Full strength: a mace charges in 34 ticks (0.6 a second).
    TestPlayer.ticks(pid, 40)

    # Fallen two blocks, landing (on the ground: no critical).
    Valimc.TestConn.replace(pid, fn s ->
      motion = %{s.player.motion | fall_distance: 2.0, on_ground: true}
      %{s | player: %{s.player | motion: motion}}
    end)

    Client.send_packet(client, :play, "attack", Wire.varint(id))
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).player.motion.fall_distance == 0.0 end)

    # At least 6 (5 + 1) at full strength, the smash's 4 a block and Density
    # I's 0.5 a block, through the zombie's 2 armour (a critical if the
    # player is still falling); without the smash a hit takes under 6.
    {:ok, dealt} = Damage.armor_absorb(15.0, 2.0, 0.0)

    Valimc.TestWait.until(fn ->
      case Store.find(store(owner), uuid) do
        {:ok, {_, id, _}} ->
          health = Valimc.TestBodies.entry(store(owner).entries[id]).body.mob.living.health.value
          health <= Valimc.Data.Float32.round(20.0 - dealt)

        _ ->
          true
      end
    end)

    _ = client
  end

  # The player lands a smash (fallen two blocks) on the zombie `uuid`, with
  # `others` around it. Those move as pushed (vanilla's mobs without goals
  # stand still).
  defp smash(ctx, enchantments, uuid, others) do
    mace = %{
      ItemStack.new("mace")
      | components: %{"minecraft:enchantments" => enchantments}
    }

    save(ctx, -90.0, %Inventory{slots: %{36 => mace}})
    {client, pid} = TestPlayer.login(ctx)
    owner = summon(ctx, uuid)
    for {other, dx, dz} <- others, do: summon(ctx, other, dx, dz, true)
    {id, _} = body(owner, uuid)
    {_, client} = Client.await(client, :play, "add_entity")
    TestPlayer.ticks(pid, 20)

    Valimc.TestConn.replace(pid, fn s ->
      motion = %{s.player.motion | fall_distance: 2.0, on_ground: true}
      %{s | player: %{s.player | motion: motion}}
    end)

    Client.send_packet(client, :play, "attack", Wire.varint(id))
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).player.motion.fall_distance == 0.0 end)
    client
  end

  # Where a body stands, by its published view (whichever section holds it).
  defp x(uuid) do
    Enum.find_value(Valimc.World.bodies(:overworld), fn {_, view} ->
      if view.uuid == uuid, do: elem(view.at, 0)
    end)
  end

  test "a smash knocks back the bodies around its target (VMC-037q)", ctx do
    near = <<13::128>>
    # 1.5 east of the target: (3.5 - 1.5) × 0.7 = 1.4 east, 0.7 up.
    _client = smash(ctx, %{}, <<12::128>>, [{near, 3.5, 0.0}])
    start = ctx.pose.x + 3.5

    Valimc.TestWait.until(fn ->
      x = x(near)
      is_float(x) and x > start + 0.5
    end)
  end

  test "Wind Burst's burst at the player lifts it and pushes the bodies around it (VMC-037q)",
       ctx do
    behind = <<16::128>>
    # 2.5 west of the player: out of the smash's reach, in the burst's 3.5.
    client = smash(ctx, %{"minecraft:wind_burst" => 1}, <<15::128>>, [{behind, -2.5, 0.0}])
    # The push comes by itself, before the burst.
    {body, client} = Client.await(client, :play, "add_entity_motion", 2_000)
    {_entity, pushed} = Wire.take_varint(body)
    {:ok, {kx, ky, kz}} = Valimc.Protocol.PackedVelocity.decode(pushed)
    {body, _client} = Client.await(client, :play, "explode", 2_000)

    <<x::float-64, _y::float-64, z::float-64, radius::float-32, _count::signed-32, _rest::binary>> =
      body

    assert {x, z, radius} == {ctx.pose.x, ctx.pose.z, 3.5}
    # The player, at the burst's centre, goes straight up.
    assert abs(kx) < 1.0e-9 and abs(kz) < 1.0e-9 and ky > 0.0

    Valimc.TestWait.until(fn ->
      x = x(behind)
      is_float(x) and x < ctx.pose.x - 2.5 - 0.3
    end)
  end

  # The zombie `uuid`'s health.
  defp health(owner, uuid), do: elem(body(owner, uuid), 1).body.mob.living.health.value

  test "a spear's jab stabs the zombie along the look and Lunge pushes the player on (VMC-037q)",
       ctx do
    spear = %{
      ItemStack.new("iron_spear")
      | components: %{"minecraft:enchantments" => %{"minecraft:lunge" => 1}}
    }

    save(ctx, -90.0, %Inventory{slots: %{36 => spear}})
    {client, pid} = TestPlayer.login(ctx)
    uuid = <<17::128>>
    # Three blocks east: within the jab's 2 to 4.5 blocks from the eye.
    owner = summon(ctx, uuid, 3.0)
    {id, _} = body(owner, uuid)
    {_, client} = Client.await(client, :play, "add_entity")
    # An iron spear charges in 19 ticks.
    TestPlayer.ticks(pid, 25)
    # An attack does nothing with a spear in hand.
    Client.send_packet(client, :play, "attack", Wire.varint(id))

    Client.send_packet(client, :play, "player_action", [
      Wire.varint(ItemTypes.action_id("stab")),
      Wire.position({0, 0, 0}),
      <<0>>,
      Wire.varint(0)
    ])

    # The spear's 3 at full strength through the zombie's 2 armour, once.
    {:ok, dealt} = Damage.armor_absorb(3.0, 2.0, 0.0)
    Valimc.TestWait.until(fn -> health(owner, uuid) < 20.0 end)
    assert health(owner, uuid) == Valimc.Data.Float32.round(20.0 - dealt)

    # Lunge I: 0.458 along the look (east), sent to the player alone.
    {payload, _client} = Client.await(client, :play, "set_entity_motion")
    me = TestPlayer.state(pid).player.entity_id
    {^me, rest} = Wire.take_varint(payload)
    {:ok, {vx, _, vz}, <<>>} = Valimc.Protocol.PackedVelocity.take(rest)
    assert vx > 0.4 and abs(vz) < 0.01
    state = TestPlayer.state(pid)
    assert state.attack.ticker == 0
    # The stab and Lunge wore the spear by one each.
    assert state.inventory.slots[36].components["minecraft:damage"] == 2
  end

  test "a raised spear charging into a zombie stabs it by the speed toward it (VMC-037q)", ctx do
    save(ctx, -90.0, %Inventory{slots: %{36 => ItemStack.new("iron_spear")}})
    {client, pid} = TestPlayer.login(ctx)
    uuid = <<18::128>>
    owner = summon(ctx, uuid, 3.0)
    {_, client} = Client.await(client, :play, "add_entity")
    TestPlayer.ticks(pid, 5)
    raise_spear(client, pid)

    # Past the spear's delay, standing still: the zombie is met but not
    # stabbed, and met again 10 ticks (the contact cooldown) later.
    Enum.reduce_while(1..30, nil, fn _, _ ->
      TestPlayer.ticks(pid, 1)
      met = map_size(TestPlayer.state(pid).attack.stabbed) == 1
      if met, do: {:halt, nil}, else: {:cont, nil}
    end)

    TestPlayer.ticks(pid, 9)

    # Moving 0.4 a tick east, 8 a second toward the zombie: the damage
    # condition (4.6) and the knockback's (5.1) hold, for 1 + floor(8 × 0.95).
    moving(pid, 0.4)

    # The stab lands within the tick.
    before = health(owner, uuid)
    TestPlayer.ticks(pid, 1)
    {:ok, dealt} = Damage.armor_absorb(8.0, 2.0, 0.0)
    assert_in_delta health(owner, uuid), before - dealt, 1.0e-4
    # The client plays the charge's hit sound on its event.
    {_, _client} = Client.await(client, :play, "entity_event")
    assert map_size(TestPlayer.state(pid).attack.stabbed) == 1
  end

  test "a charge fast enough throws a rider off (VMC-060b1)",
       ctx do
    save(ctx, -90.0, %Inventory{slots: %{36 => ItemStack.new("iron_spear")}})
    {client, pid} = TestPlayer.login(ctx)
    {pig, rider} = {<<19::128>>, <<20::128>>}
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, mount} = Body.new("minecraft:pig")
    {:ok, zombie} = Body.new("minecraft:zombie")
    mount = put_in(mount.mob.no_ai, true)
    zombie = %{zombie | mob: %{zombie.mob | vehicle: pig, no_ai: true}}
    at = {ctx.pose.x + 3.0, 64.0, ctx.pose.z}

    records =
      for {body, uuid} <- [{mount, pig}, {zombie, rider}], do: Store.body_record(body, uuid, at)

    :ok = Region.drop_items(owner, records)

    vehicle = fn ->
      with {:ok, {_, id, _}} <- Store.find(store(owner), rider),
           do: elem(Body.riding(store(owner).entries[id].body), 1)
    end

    Valimc.TestWait.until(fn -> is_integer(vehicle.()) end)
    {_, client} = Client.await(client, :play, "add_entity")
    TestPlayer.ticks(pid, 5)
    raise_spear(client, pid)

    # Once the spear's delay is over; 18 blocks a second, more than the 8 it takes.
    Enum.find(1..40, fn _ ->
      moving(pid, 0.9)
      TestPlayer.ticks(pid, 1)
      vehicle.() == nil
    end)

    assert vehicle.() == nil

    assert health(owner, rider) < 20.0
  end

  defp raise_spear(client, pid) do
    Client.send_packet(
      client,
      :play,
      "use_item",
      IO.iodata_to_binary([Wire.varint(0), Wire.varint(1), <<-90.0::float-32, 0::float-32>>])
    )

    Valimc.TestWait.until(fn -> match?(%{kind: :spear}, TestPlayer.state(pid).active_use) end)
  end

  # What its last packet moved the player by, east.
  defp moving(pid, x) do
    Valimc.TestConn.replace(pid, fn s ->
      motion = %{s.player.motion | known_movement: {x, 0.0, 0.0}, received: true}
      %{s | player: %{s.player | motion: motion}}
    end)
  end
end
