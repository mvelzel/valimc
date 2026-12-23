defmodule Valimc.HivesRegionTest do
  @moduledoc """
  Beehives in a region owner (VMC-043j2): bees go in, stay, leave honey and
  come out by day, over a section's border and a restart; what is done to a
  hive (shears, a bottle, a dispenser, breaking, fire, explosions) brings them
  out, angry or not, and Silk Touch keeps them in the item.
  """
  use ExUnit.Case, async: false
  alias Valimc.Blocks.Beehive
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{BlockEntities, Clock, Containers, Explosion, Region}

  @hive_type Valimc.Blocks.BlockEntityTypes.type_named("minecraft:beehive")
  @player <<77::128>>
  @day 1000
  @night 14_000

  setup do
    nonce = System.unique_integer([:positive])
    key = {81_000 + rem(nonce, 111) * 9, 3151}
    {rx, rz} = key
    east = {rx + 1, rz}
    base = Path.join(System.tmp_dir!(), "valimc-hives-#{nonce}")

    TestScope.isolate([key, east],
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      regionizer: false,
      random_tick_speed: 0
    )

    File.mkdir_p!(base)
    {x0, z0} = {(rx + 1) * 128, rz * 128 + 64}

    for {side, xs} <- [{key, (x0 - 24)..(x0 - 1)}, {east, x0..(x0 + 23)}] do
      floor =
        for x <- xs, z <- (z0 - 24)..(z0 + 24), into: %{} do
          {{x, 63, z}, Blocks.default_state("grass_block")}
        end

      Valimc.TestDisk.write(base, side, :items, %{records: []})
      Valimc.TestDisk.write(base, side, :blocks, floor)
    end

    before = Clock.snapshot().clocks["minecraft:overworld"].total_ticks
    advance = Clock.snapshot().advance_time
    Clock.configure({:advance_time, false})
    Clock.configure({:weather, :clear, 0})
    time(@day)

    ctx =
      join(%{key: key, east: east, border: x0, z: z0, hive: {x0 - 6, 65, z0}, base: base})

    on_exit(fn ->
      Clock.configure({"minecraft:overworld", :ticks, before})
      Clock.configure({:advance_time, advance})

      for k <- [key, east], {pid, _} <- Valimc.TestWorld.registered(k), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    step(ctx, 1)
    ctx
  end

  # Both sections in one group.
  defp join(ctx) do
    {:ok, {pid, _} = owner} = Valimc.TestWorld.item_owner(ctx.key)
    {:ok, {other, epoch}} = Valimc.TestWorld.item_owner(ctx.east)

    if other != pid do
      {:ok, [_]} = Region.hand_over(other, pid)

      Valimc.TestWait.until(fn ->
        match?({^pid, _, _}, Valimc.TestWorld.lookup(ctx.east))
      end)
    end

    :ok = TestScope.simulate({pid, epoch}, ctx.east)
    Map.merge(ctx, %{owner: owner, beyond: {pid, epoch}, pid: pid})
  end

  defp time(ticks), do: Clock.configure({"minecraft:overworld", :ticks, ticks})
  defp b(name, properties \\ %{}), do: Blocks.state(name, properties)

  defp hive(level \\ 0, facing \\ "north", name \\ "beehive"),
    do: b(name, %{"facing" => facing, "honey_level" => "#{level}"})

  defp step(ctx, ticks) do
    TestScope.simulate(ctx.pid, ctx.key)

    for n <- Enum.chunk_every(1..ticks, 200),
        do: {:ok, _} = Region.step({ctx.pid, nil}, length(n))
  end

  defp owner(ctx, {x, _, _}), do: if(x < ctx.border, do: ctx.owner, else: ctx.beyond)
  defp side(ctx, {x, _, _}), do: if(x < ctx.border, do: ctx.key, else: ctx.east)

  defp set(ctx, cell, state) do
    owner = owner(ctx, cell)
    {:ok, observed} = Region.observe_blocks(owner, [cell])
    {:ok, _} = Region.set_blocks(owner, observed.fence, %{cell => state})
  end

  defp get(ctx, cell) do
    {:ok, %{blocks: %{^cell => state}}} = Region.observe_blocks(owner(ctx, cell), [cell])
    state
  end

  defp section(ctx, key \\ nil), do: Valimc.TestRegion.section(ctx.pid, key || ctx.key)

  # Bees in the hive at `cell`: `{ticks in it, least ticks, fields}`.
  defp house(ctx, cell, bees) do
    bees =
      for {ticks, least, fields} <- bees do
        {:compound,
         %{
           "entity_data" => {:compound, Map.put(fields, "id", {:string, "minecraft:bee"})},
           "ticks_in_hive" => {:int, ticks},
           "min_ticks_in_hive" => {:int, least}
         }}
      end

    Valimc.TestRegion.replace_section(owner(ctx, cell), fn section ->
      {:ok, entities} =
        BlockEntities.write(
          section.block_entities,
          cell,
          @hive_type,
          {:compound, %{"bees" => NBT.list(bees)}}
        )

      %{section | block_entities: entities}
    end)
  end

  # Those in the block entity, their time up to date as saved.
  defp housed(ctx, cell) do
    state = Valimc.World.Section.Hives.save(section(ctx, side(ctx, cell)))

    with %{nbt: nbt} <- state.block_entities.entries[cell] do
      {:ok, {:compound, fields}} = NBT.read(nbt)
      occupants(fields["bees"])
    else
      _ -> []
    end
  end

  defp occupants(bees) do
    for {:compound, bee} <- NBT.items(bees || NBT.list([])) do
      {:compound, data} = bee["entity_data"]
      {elem(bee["ticks_in_hive"], 1), elem(bee["min_ticks_in_hive"], 1), data}
    end
  end

  defp entries(ctx),
    do: for(key <- [ctx.key, ctx.east], {_, e} <- section(ctx, key).entities.store.entries, do: e)

  defp bees(ctx),
    do:
      for(%{kind: :mob} = e <- entries(ctx), do: Valimc.TestBodies.body(e))
      |> Enum.filter(&bee?/1)

  defp bee?(body), do: body.type == "minecraft:bee"

  defp items(ctx, name) do
    id = Valimc.Protocol.ItemTypes.id(name)
    for %{kind: :item, stack: %{item_id: ^id} = stack} <- entries(ctx), do: stack
  end

  defp put(ctx, data, {x, y, z}) do
    {:ok, body} = Body.spawned("minecraft:bee", :command)
    body = %{body | data: Map.merge(body.data, data)}
    uuid = :crypto.strong_rand_bytes(16)
    at = {x + 0.5, y + 0.0, z + 0.5}
    :ok = Region.drop_items(owner(ctx, {x, y, z}), [Store.body_record(body, uuid, at)])
    step(ctx, 1)
  end

  defp until(ctx, fun, by, limit, taken \\ 0) do
    cond do
      fun.() -> taken
      taken >= limit -> flunk("not within #{limit} ticks")
      true -> until(tap(ctx, &step(&1, by)), fun, by, limit, taken + by)
    end
  end

  # A survival player at `position`, for what is done between two ticks.
  defp player(ctx, {x, y, z}) do
    for owner <- [ctx.owner, ctx.beyond] do
      Valimc.TestRegion.replace_section(owner, fn section ->
        box = {x - 0.3, y, z - 0.3, x + 0.3, y + 1.8, z + 0.3}
        body = %{uuid: @player, box: box, position: {x, y, z}}
        %{section | player_bodies: [body], player_sensed: [%{uuid: @player, invulnerable: false}]}
      end)
    end
  end

  defp use_item(ctx, {x, y, z} = cell, item, hand \\ :main) do
    stack = ItemStack.new(item)

    grant = %{
      kind: :open,
      mode: :survival,
      eye: {x + 0.5, y + 1.6, z - 1.5},
      feet: {x + 0.5, y + 0.0, z - 1.5},
      hand: hand,
      item: stack.item_id,
      held: stack,
      face: 2,
      yaw: 0.0,
      player: @player,
      secondary: false,
      main: true,
      off: false,
      expires: Valimc.TestRegion.grant_expires(2000)
    }

    Region.menu(owner(ctx, cell), self(), cell, grant)
  end

  defp targets(ctx) do
    for key <- [ctx.key, ctx.east],
        {_, %{kind: :mob, body: %{type: "minecraft:bee"}} = bee} <-
          section(ctx, key).entities.store.entries,
        do: Valimc.TestBodies.target(bee)
  end

  test "a bee with nectar goes in, stays, and comes out leaving honey", ctx do
    set(ctx, ctx.hive, hive())
    {x, y, z} = ctx.hive
    put(ctx, %{nectar: true, hive: ctx.hive, flower: {x, 64, z - 9}, crops: 3}, {x, y, z - 2})
    until(ctx, fn -> bees(ctx) == [] end, 5, 600)

    assert [{ticks, 2400, data}] = housed(ctx, ctx.hive)
    assert ticks in 0..5
    assert data["HasNectar"] == {:byte, 1}
    # What `IGNORED_BEE_TAGS` leaves out.
    for key <- ~w(UUID Pos Motion hive_pos CropsGrownSincePollination), do: refute(data[key])

    # The time before it can leave passes in the hive.
    step(ctx, 2390)
    assert bees(ctx) == []
    assert [{waited, _, _}] = housed(ctx, ctx.hive)
    assert waited == ticks + 2390
    step(ctx, 15)
    assert [bee] = bees(ctx)
    assert housed(ctx, ctx.hive) == []
    assert Beehive.honey(get(ctx, ctx.hive)) in 1..2
    assert %{nectar: false, crops: 0, hive: hive} = bee.data
    assert hive == ctx.hive
  end

  test "bees wait for the day and for room in front", ctx do
    set(ctx, ctx.hive, hive())
    {x, y, z} = ctx.hive
    time(@night)
    step(ctx, 1)
    house(ctx, ctx.hive, [{0, 5, %{}}, {0, 40, %{}}])
    step(ctx, 30)
    assert bees(ctx) == [] and length(housed(ctx, ctx.hive)) == 2

    set(ctx, {x, y, z - 1}, b("stone"))
    time(@day)
    step(ctx, 3)
    assert bees(ctx) == []

    set(ctx, {x, y, z - 1}, b("air"))
    step(ctx, 1)
    assert [_] = bees(ctx)
    assert [{_, 40, _}] = housed(ctx, ctx.hive)
    step(ctx, 15)
    assert housed(ctx, ctx.hive) == []
  end

  test "a hive keeps its bees and their time over a restart", ctx do
    set(ctx, ctx.hive, hive(2))
    step(ctx, 1)
    baby = %{"Age" => {:int, -500}, "CustomName" => {:string, "Maja"}}
    house(ctx, ctx.hive, [{7, 300, baby}])
    step(ctx, 100)
    [{ticks, 300, data}] = housed(ctx, ctx.hive)
    assert ticks == 107

    :ok = Region.flush(ctx.pid)
    TestScope.kill(ctx.pid)
    ctx = join(ctx)
    assert [{^ticks, 300, ^data}] = housed(ctx, ctx.hive)
    step(ctx, 200)
    assert [bee] = bees(ctx)
    # It grew up some while it was in.
    assert bee.data.age in -210..-190
    assert Beehive.honey(get(ctx, ctx.hive)) == 2
  end

  test "bees go in and out across a section's border", ctx do
    cell = {ctx.border, 65, ctx.z}
    # Its front is in the other section.
    set(ctx, cell, hive(0, "west"))
    put(ctx, %{nectar: true, hive: cell}, {ctx.border - 2, 65, ctx.z})
    until(ctx, fn -> bees(ctx) == [] end, 1, 600)
    assert [{_, 2400, _}] = housed(ctx, cell)

    house(ctx, cell, [{2400, 2400, %{"HasNectar" => {:byte, 1}}}])
    step(ctx, 2)
    assert [%{data: %{hive: ^cell}}] = bees(ctx)
    assert Beehive.honey(get(ctx, cell)) in 1..2
  end

  test "a full hive takes no fourth bee", ctx do
    set(ctx, ctx.hive, hive())
    {x, y, z} = ctx.hive
    house(ctx, ctx.hive, List.duplicate({0, 9000, %{}}, 3))
    put(ctx, %{nectar: true, hive: ctx.hive}, {x, y, z - 2})
    step(ctx, 200)
    assert length(housed(ctx, ctx.hive)) == 3
    assert [%{data: %{nectar: true}}] = bees(ctx)
  end

  describe "harvesting" do
    test "shears take the comb and bring out bees that turn on the player", ctx do
      set(ctx, ctx.hive, hive(5))
      house(ctx, ctx.hive, [{0, 9000, %{}}, {0, 9000, %{}}])
      time(@night)
      step(ctx, 1)
      {x, y, z} = ctx.hive
      player(ctx, {x + 0.5, y + 0.0, z - 1.5})
      assert use_item(ctx, ctx.hive, "shears") == :sheared
      assert Beehive.honey(get(ctx, ctx.hive)) == 0
      assert Enum.sum(Enum.map(items(ctx, "honeycomb"), & &1.count)) == 3
      assert housed(ctx, ctx.hive) == [] and length(bees(ctx)) == 2
      assert targets(ctx) == List.duplicate({:player, @player}, 2)
      # Nothing more to take.
      refute use_item(ctx, ctx.hive, "shears") == :sheared
    end

    test "over a campfire's smoke a bottle leaves them in", ctx do
      {x, y, z} = ctx.hive
      set(ctx, ctx.hive, hive(5))
      set(ctx, {x, y - 1, z}, b("campfire", %{"lit" => "true"}))
      house(ctx, ctx.hive, [{0, 9000, %{}}])
      step(ctx, 1)
      player(ctx, {x + 0.5, y + 0.0, z - 1.5})
      honey = ItemStack.new("honey_bottle")

      assert {:hand_use, %{hand: {:spend, ^honey}, eat: false}} =
               use_item(ctx, ctx.hive, "glass_bottle", :off)

      assert Beehive.honey(get(ctx, ctx.hive)) == 0
      assert bees(ctx) == [] and length(housed(ctx, ctx.hive)) == 1
    end

    test "a dispenser's shears and bottles, over the border", ctx do
      hive = {ctx.border, 65, ctx.z}
      dispenser = {ctx.border - 1, 65, ctx.z}
      set(ctx, hive, hive(5))
      set(ctx, dispenser, b("dispenser", %{"facing" => "east", "triggered" => "false"}))
      house(ctx, hive, [{0, 9000, %{}}])
      step(ctx, 1)
      fill(ctx, dispenser, ItemStack.new("shears"))
      fire(ctx, dispenser)
      assert Beehive.honey(get(ctx, hive)) == 0
      assert Enum.sum(Enum.map(items(ctx, "honeycomb"), & &1.count)) == 3
      # Out by day, and angry at no one.
      assert housed(ctx, hive) == []
      assert [_] = bees(ctx)
      assert targets(ctx) == [nil]
      assert %{components: %{"minecraft:damage" => 1}} = slot(ctx, dispenser)

      set(ctx, hive, hive(5))
      fill(ctx, dispenser, ItemStack.new("glass_bottle"))
      fire(ctx, dispenser)
      assert Beehive.honey(get(ctx, hive)) == 0
      assert slot(ctx, dispenser) == ItemStack.new("honey_bottle")

      set(ctx, hive, b("water"))
      fill(ctx, dispenser, ItemStack.new("glass_bottle"))
      fire(ctx, dispenser)
      assert Valimc.Blocks.HandUse.water_bottle?(slot(ctx, dispenser))

      set(ctx, hive, b("stone"))
      fill(ctx, dispenser, ItemStack.new("glass_bottle"))
      fire(ctx, dispenser)
      assert slot(ctx, dispenser) == nil
      assert [_] = items(ctx, "glass_bottle")
    end
  end

  # VMC-043j3.
  test "a dispenser's honeycomb waxes copper, over the border, or drops", ctx do
    front = {ctx.border, 65, ctx.z}
    dispenser = {ctx.border - 1, 65, ctx.z}
    set(ctx, front, b("exposed_copper"))
    set(ctx, dispenser, b("dispenser", %{"facing" => "east", "triggered" => "false"}))
    fill(ctx, dispenser, ItemStack.new("honeycomb", 3))
    fire(ctx, dispenser)
    assert get(ctx, front) == b("waxed_exposed_copper")
    assert slot(ctx, dispenser).count == 2
    assert items(ctx, "honeycomb") == []
    fire(ctx, dispenser)
    assert slot(ctx, dispenser).count == 1
    assert [%{count: 1}] = items(ctx, "honeycomb")
  end

  test "a dispenser's shears cut the leads of what is in front", ctx do
    {x, y, z} = ctx.hive
    fence = {x + 1, y - 1, z}
    set(ctx, {x, y - 1, z}, b("dispenser", %{"facing" => "east", "triggered" => "false"}))
    set(ctx, fence, Blocks.default_state("oak_fence"))
    cow = :crypto.strong_rand_bytes(16)
    {:ok, body} = Body.spawned("minecraft:cow", :command)
    body = %{body | mob: %{body.mob | no_ai: true}}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, cow, {x + 3.5, 64.0, z + 0.5})])
    step(ctx, 1)
    holder = %{id: 70, x: x + 2.5, y: 64.0, z: z + 0.5, width: 0.6, height: 1.8}
    lead = ItemStack.new("lead")
    request = %{item: lead, infinite: false, player: @player, sneaking: false, holder: holder}
    assert {:ok, %{hand: {:use, 1}}} = Region.interact_entity(ctx.owner, cow, request)
    assert use_item(ctx, fence, "lead") == :swing

    leash = fn ->
      for(%{kind: :mob} = e <- entries(ctx), do: Valimc.TestBodies.body(e).mob.leash)
    end

    assert [%{holder: {:knot, ^fence}}] = leash.()

    fill(ctx, {x, y - 1, z}, ItemStack.new("shears"))
    set(ctx, {x, y - 1, z - 1}, b("redstone_block"))
    step(ctx, 6)
    assert leash.() == [nil]
    assert [_] = items(ctx, "lead")
    refute Enum.any?(entries(ctx), &match?(%{body: %{type: "minecraft:leash_knot"}}, &1))
    assert %{components: %{"minecraft:damage" => 1}} = slot(ctx, {x, y - 1, z})
  end

  defp fill(ctx, cell, stack) do
    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:ok, entry} = Containers.observe(section.containers, cell)
      slots = put_elem(Tuple.duplicate(nil, 9), 0, stack)
      {:ok, containers, _} = Containers.replace(section.containers, cell, entry.revision, slots)
      %{section | containers: containers}
    end)
  end

  defp slot(ctx, cell) do
    {:ok, entry} = Containers.observe(section(ctx).containers, cell)
    elem(entry.slots, 0)
  end

  defp fire(ctx, {x, y, z}) do
    set(ctx, {x, y + 1, z}, b("redstone_block"))
    step(ctx, 6)
    set(ctx, {x, y + 1, z}, b("air"))
    step(ctx, 6)
  end

  # The item `stack` placed at the hive's cell, as `BlockItem` does it.
  defp place(ctx, stack) do
    {:ok, observed} = Region.observe_blocks(ctx.owner, [ctx.hive])
    state = hive(3, "north", "bee_nest")
    {:ok, batch} = Valimc.World.BlockBatch.prepare(%{ctx.hive => state})
    data = {ctx.hive, Valimc.Blocks.BlockData.compound(stack, state, ctx.hive, false)}
    expires = Valimc.TestRegion.grant_expires()
    {:ok, _} = Region.place_block(ctx.owner, observed.fence, batch, expires, data)
  end

  describe "breaking" do
    setup ctx do
      set(ctx, ctx.hive, hive(3, "north", "bee_nest"))
      house(ctx, ctx.hive, [{0, 9000, %{}}, {0, 9000, %{}}])
      step(ctx, 1)
      {x, y, z} = ctx.hive
      player(ctx, {x + 0.5, y + 0.0, z - 1.5})
      :ok
    end

    defp mine(ctx, tool) do
      block = get(ctx, ctx.hive)
      plan = Valimc.Blocks.Breaking.plan(block, ctx.hive, tool, true, %{below: 0})
      records = Enum.map(plan.drops, &Valimc.Entity.ItemDrop.pop(ctx.hive, &1))
      breaker = %{uuid: @player, tool: tool}
      :ok = Region.mine_block(ctx.owner, ctx.hive, plan.writes, records, breaker)
    end

    test "with an axe frees the bees, angry", ctx do
      mine(ctx, ItemStack.new("iron_axe"))
      assert get(ctx, ctx.hive) == 0
      assert items(ctx, "bee_nest") == []
      assert length(bees(ctx)) == 2
      assert targets(ctx) == List.duplicate({:player, @player}, 2)
    end

    test "with Silk Touch keeps them in the item, which gives them back", ctx do
      tool = ItemStack.new("iron_axe")
      tool = %{tool | components: %{"minecraft:enchantments" => %{"minecraft:silk_touch" => 1}}}
      mine(ctx, tool)
      assert bees(ctx) == []
      assert [stack] = items(ctx, "bee_nest")
      assert %{"minecraft:bees" => _, "minecraft:block_state" => _} = stack.components

      # Set down again, the hive has its honey and its bees.
      place(ctx, stack)
      assert Beehive.honey(get(ctx, ctx.hive)) == 3
      assert [{waited, 9000, _}, {_, 9000, _}] = housed(ctx, ctx.hive)
      step(ctx, 10)
      assert [{later, 9000, _}, _] = housed(ctx, ctx.hive)
      assert later == waited + 10
    end

    test "of an empty hive gives the item a table makes, with either tool", ctx do
      set(ctx, ctx.hive, hive())
      mine(ctx, ItemStack.new("iron_axe"))
      set(ctx, ctx.hive, hive())
      silk = %{"minecraft:enchantments" => %{"minecraft:silk_touch" => 1}}
      mine(ctx, %{ItemStack.new("iron_axe") | components: silk})
      assert items(ctx, "beehive") == List.duplicate(ItemStack.new("beehive"), 2)
    end

    test "in creative mode drops it with its bees", ctx do
      {:ok, observed} = Region.observe_blocks(ctx.owner, [ctx.hive])
      deadline = System.monotonic_time(:millisecond) + 2000
      :ok = Region.destroy_block(ctx.owner, observed.revision, ctx.hive, deadline)
      assert get(ctx, ctx.hive) == 0 and bees(ctx) == []
      assert [%{components: %{"minecraft:bees" => _}}] = items(ctx, "bee_nest")
      assert section(ctx).block_entities.entries[ctx.hive] == nil
    end

    test "TNT frees them, a fire charge's blast does not", ctx do
      {x, y, z} = ctx.hive
      cell = {x + 0.5, y + 0.5, z + 2.5}
      free = Region.blown_contents(ctx.owner, [ctx.hive], false)
      assert {:ok, %{}} = free
      assert bees(ctx) == [] and length(housed(ctx, ctx.hive)) == 2

      assert %{frees_bees: true} = Explosion.tnt(cell)
      assert {:ok, _} = Region.blown_contents(ctx.owner, [ctx.hive], true)
      assert length(bees(ctx)) == 2
      # The explosion's anger finds the player near.
      assert targets(ctx) == List.duplicate({:player, @player}, 2)
    end
  end

  test "fire beside a hive drives its bees out at night too", ctx do
    set(ctx, ctx.hive, hive())
    house(ctx, ctx.hive, [{0, 9000, %{}}])
    time(@night)
    step(ctx, 2)
    {x, y, z} = ctx.hive
    set(ctx, {x + 1, y - 1, z}, b("netherrack"))
    assert bees(ctx) == []
    set(ctx, {x + 1, y, z}, Blocks.default_state("fire"))
    assert [_] = bees(ctx)
    assert housed(ctx, ctx.hive) == []
  end
end
