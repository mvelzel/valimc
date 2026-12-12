defmodule Valimc.RaidFlowTest do
  @moduledoc """
  A whole raid through the server as a player meets it (VMC-044e7): a
  loopback survival client in a village drinks an ominous bottle outside it,
  walks in, gets Raid Omen and then the raid's bar and horn; it kills a
  raider itself, the harness kills the rest of each wave by command, and the
  raid is won: Hero of the Village, cheaper trades and a villager's gift.
  The same raid stopped cleanly and crashed after a frame during a wave
  comes back with its wave, omen level, heroes and members and its bar on
  the reconnected client; handed to another group and split off again
  during the wave with a ravager's rider, it goes on with one bar.

  The region steps by hand: each test drives its group's ticks, so a raid
  of six waves takes seconds.
  """
  use ExUnit.Case, async: false
  # Not async: it drives sockets and changes the world clock.
  @moduletag :tcp
  @moduletag timeout: 600_000

  alias Valimc.Data.{Blocks, EffectTypes}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{CombatPackets, Data, ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.{Clock, Region}
  import Valimc.TestPlayer, only: [living: 1, state: 1]

  @bad_omen EffectTypes.id("bad_omen")
  @raid_omen EffectTypes.id("raid_omen")
  @hero EffectTypes.id("hero_of_the_village")
  @resistance EffectTypes.id("resistance")
  @watched ~w(boss_event sound update_mob_effect remove_mob_effect open_screen merchant_offers)

  setup do
    ctx = TestPlayer.scope("Raid", {211_000, 1019}, survival: {2, false}, cleanup_radius: 2)
    day = Clock.snapshot().clocks["minecraft:overworld"].total_ticks
    {rx, rz} = ctx.key
    far = {rx + 6, rz}
    scope = TestScope.neighborhood(ctx.key, 2) ++ [far]
    TestScope.isolate(scope, item_simulation: true, region_ticks: :manual)

    {x0, z0} = {rx * 128 + 64, rz * 128 + 64}
    homes = [{x0 + 6, z0 + 3}, {x0 - 6, z0 + 4}, {x0 + 4, z0 - 6}]
    bell = {x0, 64, z0 - 3}

    # Morning, held there: villagers keep their idle schedule, in which
    # they give gifts.
    :ok = Clock.configure({"minecraft:overworld", :ticks, 1_000})
    :ok = Clock.configure({"minecraft:overworld", :paused, true})

    on_exit(fn ->
      :ok = Clock.configure({"minecraft:overworld", :paused, false})
      :ok = Clock.configure({"minecraft:overworld", :ticks, day})

      for {pid, _} <- TestWorld.registered(far),
          do: DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)
    end)

    Map.merge(ctx, %{
      far: far,
      at: {x0, z0},
      bell: bell,
      beds: homes,
      homes: Enum.map(homes, fn {x, z} -> {x + 1, 64, z} end),
      pose: %{ctx.pose | x: x0 + 0.5, z: z0 + 0.5}
    })
  end

  ## The player and its client

  defp seed(ctx, at, inventory) do
    {x, y, z} =
      case at do
        {x, z} -> {x, 64.0, z}
        xyz -> xyz
      end

    player = %{
      living: %Valimc.Living{
        health: %Valimc.Living.Health{value: 20.0},
        # The raiders cannot hurt it.
        effects: %{@resistance => [{1_000_000, 4, false, false, true}]}
      },
      x: x,
      y: y,
      z: z,
      yaw: 0.0,
      pitch: 0.0,
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      last_death: nil,
      food: %Valimc.Player.Food{}
    }

    TestPlayer.save(ctx, player, inventory)
  end

  defp sword do
    %{
      ItemStack.new("netherite_sword")
      | components: %{"minecraft:enchantments" => %{"minecraft:sharpness" => 255}}
    }
  end

  # Reads the client's packets in another process, answering what a client
  # answers (keep-alives, teleports), and passes the watched ones on.
  defp listen(client) do
    test = self()
    spawn(fn -> read_loop(client, test) end)
    client
  end

  defp read_loop(client, test) do
    case safe_read(client) do
      {:ok, id, body, client} ->
        name = Data.name(:play, :clientbound, id)
        if name in @watched, do: send(test, {:packet, name, body})
        read_loop(Client.auto_reply(client, :play, name, body), test)

      :timeout ->
        read_loop(client, test)

      :closed ->
        :ok
    end
  end

  defp safe_read(client) do
    {id, body, client} = Client.read(client)
    {:ok, id, body, client}
  rescue
    error in MatchError -> if error.term == {:error, :timeout}, do: :timeout, else: :closed
  end

  # Every watched packet received so far, oldest first.
  defp log do
    all = Process.get(:packets, []) ++ drain([])
    Process.put(:packets, all)
    all
  end

  defp drain(acc) do
    receive do
      {:packet, name, body} -> drain([{name, body} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The watched packets since `mark` (a `length(log())`).
  defp since(mark), do: Enum.drop(log(), mark)

  # Waits until `fun` holds for the packets since `mark`.
  defp await(mark, fun), do: TestWait.until(fn -> fun.(since(mark)) end)

  defp victory?({:name, nbt}), do: String.contains?(nbt, "event.minecraft.raid.victory")
  defp victory?(_), do: false

  # Boss-bar operations of the bar `id`: `:add`, `:remove`, `{:progress, p}`
  # or `{:name, nbt}`.
  defp bar_ops(packets, id) do
    for {"boss_event", <<^id::binary-16, rest::binary>>} <- packets do
      case Wire.take_varint(rest) do
        {0, _} -> :add
        {1, _} -> :remove
        {2, <<p::float-32>>} -> {:progress, p}
        {3, name} -> {:name, name}
        {other, _} -> {:other, other}
      end
    end
  end

  # The raid's horn among the sound packets (any position, any seed).
  defp horns(packets) do
    {_, payload} =
      CombatPackets.sound("minecraft:event.raid.horn", "neutral", {0.0, 0.0, 0.0}, 64.0, 1.0, 0)

    payload = IO.iodata_to_binary(payload)
    prefix = binary_part(payload, 0, byte_size(payload) - 28)
    for {"sound", body} <- packets, String.starts_with?(body, prefix), do: body
  end

  defp effects_sent(packets) do
    for {"update_mob_effect", body} <- packets do
      {_entity, rest} = Wire.take_varint(body)
      {id, rest} = Wire.take_varint(rest)
      {amplifier, rest} = Wire.take_varint(rest)
      {duration, _} = Wire.take_varint(rest)
      {id, amplifier, duration}
    end
  end

  defp teleport(pid, {x, z}) do
    :ok = TestConn.teleport(pid, %{x: x, y: 64.0, z: z, yaw: 0.0, pitch: 0.0})
    TestWait.until(fn -> not state(pid).teleport_pending end)
  end

  # A stone ledge two sections above the village's centre: out of the
  # village (its sections are at y 64-79) while the view stays in the region.
  defp ledge(ctx) do
    {x0, z0} = ctx.at
    {:ok, owner} = TestWorld.owner(ctx.key)
    stone = Blocks.default_state("stone")
    cells = for dx <- -1..1, dz <- -1..1, into: %{}, do: {{x0 + dx, 96, z0 + dz}, stone}
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(cells))
    {:ok, _} = Region.set_blocks(owner, observed.fence, cells)
    {x0 + 0.5, 97.0, z0 + 0.5}
  end

  ## The village, its group and its raid

  # A librarian without AI (it stays to trade), an unemployed villager and
  # a baby with AI, each with a bed as its home and the bell as its meeting
  # point (claims that never lapse), and Resistance V for all three.
  defp villagers(ctx) do
    {x0, z0} = ctx.at
    {:ok, owner} = TestWorld.owner(ctx.key)

    # Their beds and the bell, placed in play on the generated ground.
    cells =
      Enum.flat_map(ctx.beds, fn {x, z} ->
        [
          {{x + 1, 64, z},
           Blocks.state("red_bed", %{"facing" => "east", "part" => "head", "occupied" => "false"})},
          {{x, 64, z},
           Blocks.state("red_bed", %{"facing" => "east", "part" => "foot", "occupied" => "false"})}
        ]
      end)
      |> Map.new()
      |> Map.put(ctx.bell, Blocks.state("bell", %{"attachment" => "floor", "facing" => "north"}))

    {:ok, observed} = Region.observe_blocks(owner, Map.keys(cells))
    {:ok, _} = Region.set_blocks(owner, observed.fence, cells)

    specs = [
      {<<0x61, 1::120>>, {x0 + 2.5, z0 + 0.5}, fn body -> librarian(body) end},
      {<<0x61, 2::120>>, {x0 - 2.5, z0 + 1.5}, & &1},
      {<<0x61, 3::120>>, {x0 + 0.5, z0 + 2.5}, fn body -> put_in(body.data.age, -24_000) end}
    ]

    for {{uuid, {x, z}, made}, home} <- Enum.zip(specs, ctx.homes) do
      {:ok, body} = Body.new("minecraft:villager")
      body = made.(body)

      memories = %{
        home: {{:overworld, home}, :never},
        meeting_point: {{:overworld, ctx.bell}, :never}
      }

      body = %{body | mob: %{body.mob | ai: %{random: 11, memories: memories}}}
      :ok = Region.drop_items(owner, [Store.body_record(body, uuid, {x, 64.0, z})])
    end

    uuids = Enum.map(specs, &elem(&1, 0))

    assert {:ok, [_, _, _]} =
             Region.effect_entities(
               owner,
               uuids,
               {:add, @resistance, {1_000_000, 4, false, false, true}}
             )

    TestWait.until(fn ->
      step(ctx, 1)
      map_size(Valimc.TestRegion.section(owner).poi_claims) >= 4
    end)

    uuids
  end

  defp librarian(body) do
    body = %{body | data: %{body.data | profession: "minecraft:librarian", finalized: true}}
    put_in(body.mob.no_ai, true)
  end

  defp group(ctx) do
    {:ok, {pid, _}} = TestWorld.owner(ctx.key)
    pid
  end

  defp step(ctx, ticks) do
    pid = group(ctx)
    TestScope.simulate(pid, ctx.key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp sections(ctx) do
    pid = group(ctx)
    for {_, s} <- :sys.get_state(pid, 30_000).sections, do: {{pid, s.resource.epoch}, s.resource}
  end

  defp raid(ctx) do
    Enum.find_value(sections(ctx), fn {_, r} -> r.raids |> Map.values() |> List.first() end)
  end

  # A mob of the group by uuid: its entity id and entry.
  defp mob(ctx, uuid) do
    Enum.find_value(sections(ctx), fn {_, r} ->
      case Store.find(r.entities.store, uuid) do
        {:ok, {_, id, _}} -> {id, Valimc.TestBodies.entry(r.entities.store.entries[id])}
        _ -> nil
      end
    end)
  end

  # After a restart: the regions about the village held loaded (the wave
  # spawned up to 64 blocks out, over the region's edge), until the members
  # there have come back in.
  defp around(ctx, during) do
    size = Valimc.Data.Grid.region_size()

    for {rx, rz} = key <- TestScope.neighborhood(ctx.key) do
      {:ok, owner} = TestWorld.owner(key)
      chunks = for x <- 0..(size - 1), z <- 0..(size - 1), do: {rx * size + x, rz * size + z}
      :ok = Region.ticket(owner, key, :forced, chunks)
    end

    step_raid(ctx, 400, &(member_uuids(&1) == member_uuids(during)))
  end

  defp member_uuids(raid), do: raid.members |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  # `/kill` of every raider the raid counts.
  defp kill_wave(ctx) do
    uuids = member_uuids(raid(ctx))

    for {owner, _} <- sections(ctx) do
      TestWait.until(fn -> match?({:ok, _}, Region.kill_entities(owner, uuids)) end)
    end
  end

  # Steps 20 ticks at a time until `fun` of the raid holds.
  defp step_raid(ctx, limit, fun) do
    Enum.find_value(1..div(limit, 20), fn _ ->
      step(ctx, 20)
      current = raid(ctx)
      if fun.(current), do: current
    end) || flunk("the raid did not get there: #{inspect(Map.drop(raid(ctx), [:members]))}")
  end

  defp next_wave(ctx, wave), do: step_raid(ctx, 1_200, &(&1.groups_spawned >= wave))

  # Kills the waves left until the raid is won.
  defp win(ctx) do
    step_raid(ctx, 12_000, fn current ->
      if current.status == :ongoing and current.members != [], do: kill_wave(ctx)
      current.status == :victory
    end)
  end

  # The client kills a raider of the wave itself (a hero): next to it, with a
  # charged sword whose Sharpness takes any raider in one hit.
  defp hero_kill(ctx, pid) do
    uuid =
      raid(ctx).members
      |> Enum.map(&elem(&1, 0))
      |> Enum.find(&mob(ctx, &1))

    TestWait.until(fn ->
      case mob(ctx, uuid) do
        {id, %{body: %{mob: %{living: %{health: %{value: health}}}}} = entry} when health > 0 ->
          record = Store.record(entry)
          teleport(pid, {record.x + 1.5, record.z})
          step(ctx, 1)
          TestPlayer.ticks(pid, 20)
          Client.send_packet(ctx.client, :play, "attack", Wire.varint(id))

        _ ->
          :ok
      end

      step(ctx, 1)
      ctx.uuid in raid(ctx).heroes
    end)

    teleport(pid, {ctx.pose.x, ctx.pose.z})
    uuid
  end

  # The librarian's offers to this player: its menu opened and closed.
  defp offers(ctx, pid) do
    {id, _} = mob(ctx, <<0x61, 1::120>>)
    teleport(pid, {ctx.pose.x, ctx.pose.z})
    mark = length(log())
    Client.send_packet(ctx.client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])
    TestWait.until(fn -> match?(%{kind: :merchant}, state(pid).table_menu) end)
    offers = state(pid).table_menu.offers
    await(mark, fn packets -> Enum.any?(packets, &(elem(&1, 0) == "open_screen")) end)
    {"open_screen", screen} = Enum.find(since(mark), &(elem(&1, 0) == "open_screen"))
    {container, _} = Wire.take_varint(screen)
    Client.send_packet(ctx.client, :play, "container_close", Wire.varint(container))
    TestWait.until(fn -> state(pid).table_menu == nil end)
    offers
  end

  defp login(ctx) do
    {client, pid} = TestPlayer.login(ctx)
    {Map.put(ctx, :client, listen(client)), pid}
  end

  # The client leaves when its host goes; it comes back on a new login.
  defp relogin(ctx) do
    TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    Client.close(ctx.client)
    login(ctx)
  end

  test "a raid from an ominous bottle is won: the hero's effect, cheaper trades and a gift",
       ctx do
    bottle = %{
      ItemStack.new("ominous_bottle")
      | components: %{"minecraft:ominous_bottle_amplifier" => 1}
    }

    seed(ctx, ledge(ctx), %Inventory{slots: %{36 => sword(), 45 => bottle}})
    {client, pid} = TestPlayer.login(ctx)
    villagers = villagers(ctx)

    # The bottle in the off hand, drunk above the village: Bad Omen II,
    # which stays Bad Omen there.
    Client.send_packet(client, :play, "use_item", [
      Wire.varint(1),
      Wire.varint(1),
      <<0.0::float-32, 0.0::float-32>>
    ])

    TestWait.until(fn -> state(pid).active_use != nil end)
    TestPlayer.ticks(pid, 32)
    assert living(pid).effects[@bad_omen] == [{120_000, 1, false, false, true}]
    assert state(pid).inventory.slots[45] == nil
    TestPlayer.tick(pid)
    refute Map.has_key?(living(pid).effects, @raid_omen)

    # It walks into the village: Raid Omen II.
    ctx = Map.put(ctx, :client, listen(client))
    teleport(pid, {ctx.pose.x, ctx.pose.z})
    TestPlayer.tick(pid)
    assert [{600, 1, false, true, true}] = living(pid).effects[@raid_omen]
    await(0, &({@raid_omen, 1, 600} in effects_sent(&1)))
    # Bad Omen goes the tick after (vanilla's effect loop stops on the new
    # effect).
    TestPlayer.tick(pid)
    refute Map.has_key?(living(pid).effects, @bad_omen)
    before = offers(ctx, pid)
    assert before != [] and Enum.all?(before, &(&1.special_price == 0))

    # Its last tick makes the raid at the village (level 2: a bonus wave).
    TestPlayer.put_living(pid, fn living ->
      %{living | effects: Map.put(living.effects, @raid_omen, [{2, 1, false, true, true}])}
    end)

    TestPlayer.ticks(pid, 2)
    refute Map.has_key?(living(pid).effects, @raid_omen)
    assert %{omen_level: 2, groups: 5, started: false, id: id} = raid(ctx)

    # The bar within 20 ticks, the horn with the first wave.
    step(ctx, 20)
    await(0, &(:add in bar_ops(&1, id)))
    started = next_wave(ctx, 1)
    assert started.members != []
    await(0, &(horns(&1) != []))

    hero_kill(ctx, pid)
    won = win(ctx)
    assert won.groups_spawned == 6 and won.heroes == [ctx.uuid]
    # The bar's name follows on the raid's next tick.
    step(ctx, 20)
    await(0, &Enum.any?(bar_ops(&1, id), fn op -> victory?(op) end))
    assert Enum.count(bar_ops(log(), id), &(&1 == :add)) == 1

    # Hero of the Village at level 2 once the victory's frame is durable.
    TestWait.until(fn ->
      living(pid).effects[@hero] == [{48_000, 1, false, false, true}]
    end)

    await(0, &({@hero, 1, 48_000} in effects_sent(&1)))

    # Every trade costs less for the hero (at least one emerald less).
    cheaper = offers(ctx, pid)
    assert length(cheaper) == length(before)
    assert Enum.all?(cheaper, &(&1.special_price < 0))

    # After the celebration a villager that sees the hero throws it a gift:
    # wheat seeds from the unemployed villager, a poppy from the baby.
    gifts = MapSet.new(~w(minecraft:wheat_seeds minecraft:poppy), &ItemTypes.id/1)
    [_, adult, baby] = villagers

    gift =
      Enum.find_value(1..400, fn n ->
        # Stand by one of them now and then: they walk about.
        if rem(n, 10) == 1 do
          near = if rem(div(n, 10), 2) == 0, do: adult, else: baby
          {_, entry} = mob(ctx, near)
          record = Store.record(entry)
          teleport(pid, {record.x + 1.0, record.z})
        end

        step(ctx, 20)

        Enum.find_value(sections(ctx), fn {_, r} ->
          Enum.find_value(r.entities.store.entries, fn {_, entry} ->
            if entry.kind == :item and MapSet.member?(gifts, entry.stack.item_id),
              do: entry.stack
          end)
        end)
      end)

    assert gift, "no villager threw a gift"
  end

  test "a raid stopped cleanly and crashed during a wave comes back as it was", ctx do
    seed(ctx, {ctx.pose.x, ctx.pose.z}, %Inventory{slots: %{36 => sword()}})
    {ctx, pid} = login(ctx)
    _ = villagers(ctx)
    {x0, z0} = ctx.at
    {:ok, %{id: id}} = Region.raid_omen({group(ctx), nil}, {x0, 64, z0}, 1)
    next_wave(ctx, 1)
    hero_kill(ctx, pid)
    kill_wave(ctx)

    # Wave 2 is out.
    during = next_wave(ctx, 2)
    assert during.status == :ongoing and during.members != []
    await(0, &(:add in bar_ops(&1, id)))

    same = fn back ->
      assert back.id == id

      assert {back.groups_spawned, back.omen_level, back.heroes, back.status} ==
               {2, 2, [ctx.uuid], :ongoing}

      # Members relinked from their saved raid ids, their health not counted again.
      assert member_uuids(back) == member_uuids(during)
      assert back.total_health == during.total_health
    end

    # A clean stop: everything saved; the player is disconnected.
    :ok = DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, group(ctx))
    mark = length(log())
    {ctx, _pid} = relogin(ctx)
    same.(around(ctx, during))
    await(mark, &(:add in bar_ops(&1, id)))

    # A crash after a frame: the frame has what changed since the restart.
    :ok = Region.flush(group(ctx))
    TestScope.kill(group(ctx))
    mark = length(log())
    {ctx, pid} = relogin(ctx)
    same.(around(ctx, during))
    await(mark, &(:add in bar_ops(&1, id)))

    # It ends as it would have: won, the hero granted on its new session.
    assert %{status: :victory, heroes: [hero]} = win(ctx)
    assert hero == ctx.uuid
    TestWait.until(fn -> living(pid).effects[@hero] == [{48_000, 1, false, false, true}] end)
  end

  test "a raid handed to another group and split off during a wave keeps its riders and bar",
       ctx do
    seed(ctx, {ctx.pose.x, ctx.pose.z}, %Inventory{})
    {ctx, _pid} = login(ctx)
    _ = villagers(ctx)
    {x0, z0} = ctx.at
    # Level 1 on normal: five waves, a ravager carrying a pillager in the fifth.
    {:ok, %{id: id}} = Region.raid_omen({group(ctx), nil}, {x0, 64, z0}, 0)

    for wave <- 1..4 do
      next_wave(ctx, wave)
      kill_wave(ctx)
    end

    fifth = next_wave(ctx, 5)
    await(0, &(:add in bar_ops(&1, id)))

    # The rider names the ravager it rides.
    stacks = fn ->
      for uuid <- member_uuids(raid(ctx)),
          {_, entry} = mob(ctx, uuid),
          vehicle = entry.body.mob.vehicle,
          vehicle != nil,
          do: {uuid, vehicle}
    end

    riders = stacks.()
    assert [{_, ravager}] = riders
    assert {_, %{body: %{type: "minecraft:ravager"}}} = mob(ctx, ravager)

    mark = length(log())

    kept = fn ->
      current = raid(ctx)
      assert current.id == id and current.groups_spawned == 5 and current.status == :ongoing
      assert member_uuids(current) == member_uuids(fifth)
      assert current.total_health == fifth.total_health
      assert stacks.() == riders
      # One bar the whole time: no second add, no removal.
      refute Enum.any?(bar_ops(since(mark), id), &(&1 in [:add, :remove]))
    end

    # The merge: the village's group joins one six sections east.
    {:ok, {other, _}} = TestWorld.owner(ctx.far)
    source = group(ctx)
    assert other != source
    keys = Region.sections(source)
    {:ok, [_ | _]} = Region.hand_over(source, other)
    TestWait.until(fn -> group(ctx) == other end)
    step(ctx, 20)
    kept.()

    # The split: the village's sections leave in a new group.
    {:ok, split, [_ | _]} = Region.split(other, :overworld, keys)
    TestWait.until(fn -> group(ctx) == split end)
    step(ctx, 20)
    kept.()

    # It ends there: won, on the same bar.
    assert %{status: :victory, groups_spawned: 5} = win(ctx)
    step(ctx, 20)
    await(mark, &Enum.any?(bar_ops(&1, id), fn op -> victory?(op) end))
    refute Enum.any?(bar_ops(since(mark), id), &(&1 == :add))
  end
end
