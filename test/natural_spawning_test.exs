defmodule Valimc.NaturalSpawningTest do
  @moduledoc """
  Natural spawning in a group (VMC-042a): the caps hold for one player, for
  two players in one group and for players in separate groups; mobs despawn
  at vanilla's distances and in peaceful; a name tag makes a mob persistent.
  A spawner block spawns near a player, a swamp hut's piece its witches
  (VMC-042b). A village's cat spawner brings a cat near five claimed homes,
  not four (VMC-044a3); the trader spawner brings a wandering trader to wander
  by its player (VMC-044a4), and its llamas (VMC-046c4).
  The oracle stage `natural_spawning` holds the rules' fixtures.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.{EntityTypes, Grid}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.TestScope
  alias Valimc.World.{Region, RegionData, Spawning}

  @night %{
    dimension: "minecraft:overworld",
    zoom_seed: 0,
    seed: 0,
    sea_level: 63,
    max_y: 319,
    darken: 11,
    thundering: false,
    difficulty: 2,
    slime_chance: 0.0,
    spawns: 0,
    border: {-29_999_984.0, -29_999_984.0, 29_999_984.0, 29_999_984.0}
  }

  setup do
    Spawning.install!()
    # The group's MobWorld, owned by the test process that plans its ticks.
    Process.put(:spawn_world, Valimc.Native.mob_world_new())
    nonce = System.unique_integer([:positive])
    base = Path.join(System.tmp_dir!(), "valimc-spawning-#{nonce}")
    # Two sections far enough apart for separate groups.
    keys = [{70_000 + rem(nonce, 300) * 9, 2600}, {70_000 + rem(nonce, 300) * 9 + 5, 2600}]

    TestScope.isolate(Enum.flat_map(keys, &TestScope.neighborhood/1),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual
    )

    File.mkdir_p!(base)

    owners =
      for key <- keys do
        Valimc.TestDisk.write(base, key, :items, %{records: []})
        {:ok, owner} = Valimc.TestWorld.item_owner(key)
        {key, owner}
      end

    on_exit(fn ->
      for key <- keys,
          k <- TestScope.neighborhood(key),
          {pid, _} <- Valimc.TestWorld.registered(k) do
        try do
          TestScope.kill(pid)
        catch
          :exit, _ -> :ok
        end
      end

      File.rm_rf(base)
    end)

    %{owners: owners}
  end

  # A group of the owners' sections, every chunk simulated, as a group's
  # tick reads them.
  defp group(owners, players, env, spawning, tick) do
    size = Grid.region_size()

    sections =
      for owner <- owners, into: %{} do
        resource = Valimc.TestRegion.section(owner)
        {rx, rz} = resource.key

        chunks =
          for x <- 0..(size - 1),
              z <- 0..(size - 1),
              into: MapSet.new(),
              do: {rx * size + x, rz * size + z}

        {resource.key, put_in(resource.tickets.simulated, chunks)}
      end

    %{
      world: Process.get(:spawn_world),
      sections: sections,
      players: players,
      spawning: spawning,
      environment: env,
      dimension: :overworld,
      rest: fn -> [] end,
      game_time: tick
    }
    |> Map.merge(
      for(shared when shared != nil <- [Process.get(:shared)], into: %{}, do: {:shared, shared})
    )
  end

  # A tick's plan, applied in the owners.
  defp tick(owners, players, env, spawning, tick) do
    owners = List.wrap(owners)
    group = group(owners, players, env, spawning, tick)
    {spawning, plan, carts} = Spawning.plan(group)
    {sections, plan} = RegionData.spawn_packs(group.sections, plan)
    by_key = Map.new(owners, &{Valimc.TestRegion.section(&1).key, &1})

    for {key, {records, discards, _events}} <- plan do
      Valimc.TestRegion.replace_section(
        by_key[key],
        &RegionData.spawned(%{&1 | ai_random: sections[key].ai_random}, records, discards)
      )
    end

    for {key, id, delay, restarted} <- carts do
      Valimc.TestRegion.replace_section(
        by_key[key],
        &Valimc.World.Section.Carts.counted(&1, id, delay, restarted)
      )
    end

    {spawning, plan}
  end

  defp mobs(owner) do
    for {_, %{kind: :mob, body: body, entity: e}} <-
          Valimc.TestRegion.section(owner).entities.store.entries,
        do: {body.type, {e.x, e.y, e.z}}
  end

  defp monsters_near(mobs, {px, _, pz}) do
    Enum.count(mobs, fn {type, {x, _, z}} ->
      EntityTypes.fetch(type).category == :monster and
        (div_floor(x) * 16 + 8 - px) ** 2 + (div_floor(z) * 16 + 8 - pz) ** 2 < 16_384
    end)
  end

  defp div_floor(v), do: Integer.floor_div(floor(v), 16)

  defp centre({rx, rz}, dx, dz), do: {rx * 128 + dx * 1.0, 64.0, rz * 128 + dz * 1.0}

  defp run(owners, players, ticks) do
    Enum.reduce(1..ticks, Spawning.new(), fn t, spawning ->
      elem(tick(owners, players, @night, spawning, t), 0)
    end)
  end

  test "one player's monsters stop at the cap of 70", %{owners: [{key, owner} | _]} do
    {x, y, z} = centre(key, 64, 64)
    run(owner, [{x, y, z, false, false}], 400)
    near = monsters_near(mobs(owner), {x, y, z})
    # The cap stops a category at the next chunk; one attempt adds at most a
    # cluster of four, each with a rider (a jockey's comes above the cap).
    assert near in 66..77
    # Every spawn kept vanilla's 24 blocks from the player.
    assert Enum.all?(mobs(owner), fn {_, {mx, my, mz}} ->
             (mx - x) ** 2 + (my - y) ** 2 + (mz - z) ** 2 > 576
           end)
  end

  test "the caps hold too where several threads try the chunks", %{
    owners: [{a_key, a}, {b_key, b}]
  } do
    {ax, ay, az} = centre(a_key, 64, 64)
    {bx, by, bz} = centre(b_key, 64, 64)
    players = [{ax, ay, az, false, false}, {bx, by, bz, false, false}]
    Process.put(:shared, 1)
    run([a, b], players, 400)
    assert monsters_near(mobs(a), {ax, ay, az}) in 66..77
    assert monsters_near(mobs(b), {bx, by, bz}) in 66..77

    # No two of what spawned stand in one another.
    boxes =
      for owner <- [a, b],
          {_, %{kind: :mob, body: body, entity: e}} <-
            Valimc.TestRegion.section(owner).entities.store.entries,
          Body.riding(body) == {[], nil},
          do: Body.box(body, {e.x, e.y, e.z})

    assert length(boxes) > 100

    for {box, i} <- Enum.with_index(boxes),
        other <- Enum.drop(boxes, i + 1),
        do: refute(Valimc.Data.Box.intersects?(box, other))
  end

  test "the threads that try the chunks make no difference", %{owners: [{key, owner} | _]} do
    {x, y, z} = centre(key, 64, 64)
    Process.put(:shared, 1)
    group = group([owner], [{x, y, z, false, false}], @night, Spawning.new(), 1)

    places = fn {_, plan, _} ->
      for {key, {records, _, _}} <- plan, r <- records, do: {key, r.type, r.x, r.y, r.z}
    end

    ticks = fn -> for n <- 1..60, do: places.(Spawning.plan(put_in(group.spawning.random, n))) end
    first = ticks.()
    assert List.flatten(first) != []
    assert first == ticks.()
  end

  test "at noon nothing spawns on a lit sky platform, only in its shadow", %{
    owners: [{key, owner} | _]
  } do
    {x, _, z} = centre(key, 64, 64)
    {bx, bz} = {trunc(x), trunc(z)}
    stone = Valimc.Data.Blocks.default_state("stone")
    edits = for dx <- -20..20, dz <- -20..20, into: %{}, do: {{bx + dx, 149, bz + dz}, stone}
    {:ok, observed} = Region.observe_blocks(owner, [{bx, 149, bz}])
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
    noon = %{@night | darken: 0}

    Enum.reduce(1..400, Spawning.new(), fn t, spawning ->
      elem(tick(owner, [{x, 150.0, z, false, false}], noon, spawning, t), 0)
    end)

    assert monsters_near(mobs(owner), {x, 64, z}) > 0
    assert Enum.all?(mobs(owner), fn {_, {_, y, _}} -> y < 149 end)
  end

  test "two players of one group each hold their own local cap", %{
    owners: [{a_key, a}, {b_key, b}]
  } do
    # One group holding both sections, a player in each, 640 blocks apart.
    {ax, ay, az} = centre(a_key, 64, 64)
    {bx, by, bz} = centre(b_key, 64, 64)
    run([a, b], [{ax, ay, az, false, false}, {bx, by, bz, false, false}], 400)
    assert monsters_near(mobs(a), {ax, ay, az}) in 66..77
    assert monsters_near(mobs(b), {bx, by, bz}) in 66..77
  end

  test "players in separate groups spawn under their own caps", %{
    owners: [{a_key, a}, {b_key, b}]
  } do
    {ax, ay, az} = centre(a_key, 64, 64)
    {bx, by, bz} = centre(b_key, 64, 64)
    run(a, [{ax, ay, az, false, false}], 300)
    run(b, [{bx, by, bz, false, false}], 300)
    assert monsters_near(mobs(a), {ax, ay, az}) in 66..77
    assert monsters_near(mobs(b), {bx, by, bz}) in 66..77
  end

  test "a spectator neither spawns nor keeps mobs", %{owners: [{key, owner} | _]} do
    {x, y, z} = centre(key, 64, 64)
    run(owner, [{x, y, z, true, false}], 100)
    assert mobs(owner) == []
    # Nor does a chunk count the time one stays near it (VMC-097j).
    assert Valimc.World.Blocks.inhabited(Valimc.TestRegion.section(owner).blocks) == %{}
  end

  # VMC-097j; what the difficulty makes of it the oracle stage `hostile_spawns` holds.
  test "chunks get harder by each tick a player stays near", %{owners: [{key, owner} | _]} do
    {x, y, z} = centre(key, 0, 0)
    run(owner, [{x, y, z, false, false}], 3)
    blocks = Valimc.TestRegion.section(owner).blocks
    {cx, cz} = Grid.chunk_key(floor(x), floor(z))
    # Within 128 blocks of their middles, flat (`anyPlayerCloseEnoughForSpawning`).
    near =
      for dx <- 0..7,
          dz <- 0..7,
          (dx * 16 + 8) ** 2 + (dz * 16 + 8) ** 2 < 16_384,
          do: {cx + dx, cz + dz}

    assert Valimc.World.Blocks.inhabited(blocks) == Map.new(near, &{&1, 3})
    here = &Valimc.World.NearDifficulty.at(:overworld, blocks, &1)
    hours = %{{cx, cz} => 3_600_000}

    Valimc.TestRegion.replace_section(owner, fn section ->
      Valimc.World.Blocks.put_inhabited(section.blocks, hours)
      section
    end)

    assert here.({x, y, z}).effective > here.({x + 16, y, z}).effective
  end

  defp place(owner, type, {x, y, z}, persistent \\ false) do
    {:ok, body} = Body.new(type)
    body = if persistent, do: Body.name(body, {:string, "Kept"}), else: body
    uuid = :crypto.strong_rand_bytes(16)
    :ok = Region.drop_items(owner, [Store.body_record(body, uuid, {x, y, z})])
    uuid
  end

  defp alive?(owner, uuid),
    do: match?({:ok, _}, Store.find(Valimc.TestRegion.section(owner).entities.store, uuid))

  test "mobs despawn at vanilla's distances; animals and named mobs stay", %{
    owners: [{key, owner} | _]
  } do
    # The player in a corner of the section, the mobs across it.
    {x, y, z} = centre(key, 2, 2)
    near = place(owner, "minecraft:zombie", {x + 20, y, z})
    mid = place(owner, "minecraft:zombie", {x + 100, y, z})
    far = place(owner, "minecraft:zombie", {x + 92, y, z + 92})
    cow = place(owner, "minecraft:cow", {x + 100, y, z + 100})
    named = place(owner, "minecraft:zombie", {x + 110, y, z + 80}, true)
    wild_fish = place(owner, "minecraft:cod", {x + 100, y, z + 100})
    {:ok, fish} = Valimc.Entity.Bucketable.release(Valimc.Protocol.ItemStack.new("cod_bucket"))
    bucketed = :crypto.strong_rand_bytes(16)
    :ok = Region.drop_items(owner, [Store.body_record(fish, bucketed, {x + 105, y, z + 100})])
    # No spawning: a day without monsters (a full sky; persistent categories wait).
    env = %{@night | darken: 0, difficulty: 2}
    {_, _} = tick(owner, [{x, y, z, false, false}], env, Spawning.new(), 3)
    assert alive?(owner, near) and alive?(owner, mid)
    refute alive?(owner, far)
    refute alive?(owner, wild_fish)
    assert alive?(owner, bucketed)
    assert alive?(owner, cow) and alive?(owner, named)

    # Peaceful: one tick discards every monster, named or not; the cow stays.
    {_, _} = tick(owner, [{x, y, z, false, false}], %{env | difficulty: 0}, Spawning.new(), 5)
    refute alive?(owner, near) or alive?(owner, mid) or alive?(owner, named)
    assert alive?(owner, cow)
    assert alive?(owner, bucketed)
  end

  test "a name tag names a mob and makes it persistent, over a record", %{
    owners: [{key, owner} | _]
  } do
    {x, y, z} = centre(key, 64, 64)
    uuid = place(owner, "minecraft:pig", {x, y, z})
    name = {:compound, %{"text" => {:string, "Wilbur"}}}
    assert :ok = Region.name_entity(owner, uuid, name)
    store = Valimc.TestRegion.section(owner).entities.store
    {:ok, {_, id, _}} = Store.find(store, uuid)
    entry = Valimc.TestBodies.entry(store.entries[id])
    assert entry.body.custom_name == name and entry.body.mob.persistent
    {:ok, restored} = Body.restore(Body.record(entry.body))
    assert restored.custom_name == name and restored.mob.persistent
    # Observers see the name (entity data field 2).
    [{_, metadata} | _] = Body.pairing(1, entry.body)
    assert :binary.match(metadata, "Wilbur") != :nomatch
  end

  test "a spawner block spawns its blazes around it while a player is near, up to six", %{
    owners: [{key, owner} | _]
  } do
    {x, y, z} = centre(key, 64, 64)
    {sx, sz} = {trunc(x) + 3, trunc(z)}
    spawner = {sx, 64, sz}
    state = Valimc.Data.Blocks.default_state("spawner")

    Valimc.TestRegion.replace_section(owner, fn resource ->
      :ok = Valimc.World.Blocks.put(resource.blocks, %{spawner => state})

      {:ok, entries} =
        Valimc.Worldgen.FullChunk.block_entities(
          [
            %{
              position: spawner,
              state: state,
              kind: "minecraft:mob_spawner",
              loot_table: nil,
              loot_seed: 0,
              spawner_entity: "minecraft:blaze",
              bees: [],
              exit: nil,
              nbt: nil
            }
          ],
          %{}
        )

      {:ok, entities} = Valimc.World.BlockEntities.add(resource.block_entities, entries)
      %{resource | block_entities: entities}
    end)

    # A night: a blaze needs the darkness a monster's walk target asks for.
    env = @night
    player = [{x, y, z, false, false}]
    # Each is heard where it appears (VMC-097a).
    alias Valimc.World.GameEvents
    GameEvents.listen(:ear, spawner, 16)

    spawning =
      Enum.reduce(1..399, Spawning.new(), fn t, spawning ->
        elem(tick(owner, player, env, spawning, t), 0)
      end)

    blazes = for {"minecraft:blaze", at} <- mobs(owner), do: at
    assert length(blazes) in 1..6
    heard = GameEvents.take()
    assert length(heard) >= length(blazes)
    assert Enum.all?(heard, &(&1.event == :entity_place and &1.source.kind == "minecraft:blaze"))

    assert Enum.all?(blazes, fn {bx, by, bz} ->
             abs(bx - sx - 0.5) <= 4 and abs(bz - sz - 0.5) <= 4 and by in [63.0, 64.0, 65.0]
           end)

    # The countdown restarted after the spawns, and stops with no player in range.
    delay = fn ->
      Map.new(Valimc.Native.mob_world_spawners(Process.get(:spawn_world)))[spawner]
    end

    before = delay.()
    assert before in 0..800
    far = [{x - 40, y, z, false, false}]
    {_spawning, _} = tick(owner, far, env, spawning, 399)
    assert delay.() == before
  end

  # VMC-097j; the oracle stage `hostile_spawns` holds where it comes and what it draws.
  test "a zombie hurt on hard calls another for who hurt it, and each calls less", %{
    owners: [{key, owner} | _]
  } do
    {x, y, z} = centre(key, 64, 64)
    {:ok, body} = Body.new("minecraft:zombie")
    chance = %{"minecraft:spawn_reinforcements" => %{base: 1.0, modifiers: []}}
    body = %{body | mob: %{body.mob | attributes: chance, persistent: true}}
    :ok = Region.drop_items(owner, [Store.body_record(body, <<5::128>>, {x + 3, y, z})])
    golem = %{uuid: <<6::128>>, entity_id: 6, player: false, type: "minecraft:iron_golem"}
    source = Valimc.Living.DamageSource.new(:mob_attack)
    hit = %{source: source, attacker: golem, direct: golem}

    hurt = fn amount ->
      hit = Map.put(hit, :amount, amount)

      Valimc.TestRegion.replace_section(owner, fn section ->
        {:ok, {_, id, _}} = Store.find(section.entities.store, <<5::128>>)

        {_, section} =
          Valimc.World.Section.Shots.projectile_hurt(section, %{ref: {:mob, id}}, hit)

        section
      end)
    end

    zombies = fn ->
      store = Valimc.TestRegion.section(owner).entities.store
      for {_, %{kind: :mob} = e} <- store.entries, do: Valimc.TestBodies.entry(e)
    end

    # No player that counts is near enough to keep it away.
    player = [{x, y, z, true, false}, {x, 300.0, z, false, false}]
    hurt.(1.0)
    {spawning, _} = tick(owner, player, %{@night | difficulty: 2}, Spawning.new(), 1)
    called = fn -> Enum.filter(zombies.(), &(&1.body.mob.patch != nil)) end
    assert called.() == []

    # What its hurt on normal asked for is gone. (A call may find no dark spot.)
    Enum.reduce_while(2..12, spawning, fn n, spawning ->
      hurt.(n * 1.0)
      {spawning, _} = tick(owner, player, %{@night | difficulty: 3}, spawning, n)
      if called.() == [], do: {:cont, spawning}, else: {:halt, spawning}
    end)

    assert [%{body: %{type: "minecraft:zombie"} = came}] = called.()
    assert came.mob.finalize == :reinforcement
    assert came.mob.patch.target == {:mob, <<6::128>>}
    caller = Enum.find(zombies.(), &(&1.entity.uuid == <<5::128>>))

    assert %{modifiers: [{"minecraft:reinforcement_caller_charge", -0.05, 0}]} =
             caller.body.mob.attributes["minecraft:spawn_reinforcements"]
  end

  # VMC-046b3
  test "a spawner minecart spawns around itself and keeps its countdown", %{
    owners: [{key, owner} | _]
  } do
    {x, y, z} = centre(key, 64, 64)
    {:ok, body} = Body.new("minecraft:spawner_minecart")
    entity = {:compound, %{"id" => {:string, "minecraft:blaze"}}}
    data = {:compound, %{"entity" => entity}}
    body = put_in(body.data.spawn_data, data)
    uuid = <<77::128>>
    record = Valimc.Entity.Store.body_record(body, uuid, {x + 3.5, y, z + 0.5})
    :ok = Valimc.World.Region.place_vehicle(owner, record)

    delay = fn ->
      store = Valimc.TestRegion.section(owner).entities.store
      {:ok, {_, id, _}} = Valimc.Entity.Store.find(store, uuid)
      store.entries[id].body.data.delay
    end

    # No player is in range, then one is.
    far = [{x - 40, y, z, false, false}]
    {spawning, _} = tick(owner, far, @night, Spawning.new(), 1)
    assert delay.() == 20
    player = [{x, y, z, false, false}]
    {spawning, _} = tick(owner, player, @night, spawning, 2)
    assert delay.() == 19

    Enum.reduce(3..399, spawning, fn t, spawning ->
      elem(tick(owner, player, @night, spawning, t), 0)
    end)

    blazes = for {"minecraft:blaze", at} <- mobs(owner), do: at
    assert length(blazes) in 1..6

    assert Enum.all?(blazes, fn {bx, _, bz} ->
             abs(bx - x - 3.5) <= 4 and abs(bz - z - 0.5) <= 4
           end)

    assert delay.() in 0..800
  end

  test "inside a swamp hut's piece the monsters are witches", %{owners: [{key, owner} | _]} do
    {x, y, z} = centre(key, 64, 64)
    # A hut's start kept by every chunk of the section, its piece the east half: about
    # half of the seventy monsters stand in it.
    {rx, rz} = key
    piece = [rx * 128 + 64, 64, rz * 128, rx * 128 + 127, 70, rz * 128 + 127]
    kept = [{"minecraft:swamp_hut", piece, [piece]}]
    chunks = for cx <- 0..7, cz <- 0..7, do: {rx * 8 + cx, rz * 8 + cz}

    Valimc.TestRegion.replace_section(
      owner,
      &%{&1 | structures: Map.new(chunks, fn c -> {c, kept} end)}
    )

    run(owner, [{x, y, z, false, false}], 400)

    {inside, outside} =
      for(
        {type, {mx, _, _}} <- mobs(owner),
        EntityTypes.fetch(type).category == :monster,
        do: {type, mx}
      )
      |> Enum.split_with(fn {_, mx} -> mx >= rx * 128 + 64 end)

    assert inside != [] and Enum.all?(inside, &match?({"minecraft:witch", _}, &1))
    # A pack begun inside may wander out, but the plains keep their own monsters.
    assert Enum.any?(outside, &(not match?({"minecraft:witch", _}, &1)))
  end

  test "a village's cat spawner brings a cat near five claimed homes, not four", %{
    owners: [{key, owner} | _]
  } do
    {x, y, z} = centre(key, 64, 64)
    head = Valimc.Data.Blocks.state("red_bed", %{"facing" => "east", "part" => "head"})
    homes = for n <- 0..4, do: {floor(x) + 2 * n, 64, floor(z) + 3}
    for pos <- homes, do: Valimc.TestBlocks.set(pos, head)
    day = %{@night | darken: 0}
    player = [{x, y, z, false, false}]

    cats = fn claims ->
      Valimc.TestRegion.replace_section(
        owner,
        &%{&1 | poi_claims: Map.new(claims, fn p -> {p, 1} end)}
      )

      # Ten tries of the spawner, each a tick it comes up in.
      Enum.reduce(1..10, Spawning.new(), fn t, spawning ->
        elem(tick(owner, player, day, Map.put(spawning, :cats, 0), t), 0)
      end)

      Enum.count(mobs(owner), &(elem(&1, 0) == "minecraft:cat"))
    end

    assert cats.(Enum.take(homes, 4)) == 0
    assert cats.(homes) > 0
  end

  test "the trader spawner brings a wandering trader to wander by its player", %{
    owners: [{key, owner} | _]
  } do
    {x, y, z} = centre(key, 64, 64)
    player = [{x, y, z, false, false}]
    day = %{@night | darken: 0}

    # Three tries near the player, of which one may find no room.
    Enum.reduce(1..3, Spawning.new(), fn t, spawning ->
      elem(tick(owner, player, day, put_in(spawning.traders.try, {x, y, z}), t), 0)
    end)

    store = Valimc.TestRegion.section(owner).entities.store

    traders =
      for {_, %{body: %{type: "minecraft:wandering_trader"}, entity: e} = entry} <- store.entries,
          do: {Valimc.TestBodies.body(entry), e}

    assert [{body, e} | _] = traders
    reference = {floor(x), floor(y), floor(z)}
    assert body.data.despawn_delay == 48_000 and body.data.wander_target == reference
    assert body.mob.home == {reference, 16}
    assert abs(e.x - x) <= 48.5 and abs(e.z - z) <= 48.5 and e.y == 64.0

    # Each leads two trader llamas, which came near it (VMC-046c4), and finds
    # them by its uuid as after a load.
    TestScope.simulate(elem(owner, 0), key)
    {:ok, _} = Region.step(owner, 2)
    entries = Valimc.TestRegion.section(owner).entities.store.entries

    at =
      for {id, %{body: %{type: "minecraft:wandering_trader"}, entity: e}} <- entries,
          do: {e.uuid, id, e}

    ids = Map.new(at, fn {uuid, id, _} -> {uuid, id} end)

    llamas =
      for {id, %{body: %{type: "minecraft:trader_llama"}, native: ref}} <- entries do
        [%{mob: %{leash: %{holder: {:mob, trader}}}} = llama] =
          Valimc.Native.mob_section_records(ref, [id])

        [{_, _, {holder, _}, _, _}] = Valimc.Native.mob_section_oracle_minds(ref, [id])
        assert holder == Map.get(ids, trader, holder)
        assert llama.data.despawn_delay in 47_990..48_000
        trader
      end

    assert llamas != [] and Enum.max(Map.values(Enum.frequencies(llamas))) <= 2
  end

  test "a tick's environment reads the published clock, weather and settings" do
    env = Spawning.environment(:overworld)
    assert env.dimension == "minecraft:overworld" and env.sea_level == 63 and env.max_y == 319
    assert env.darken in 0..15 and env.difficulty in 0..3
    nether = Spawning.environment(:the_nether)
    # The Nether's sky light level is 4 at any time: a darkening of 11.
    assert nether.darken == 11 and not nether.thundering
  end

  test "generated chunks get the biome's creatures on their grass", %{owners: [{_key, owner} | _]} do
    resource = Valimc.TestRegion.section(owner)
    {rx, rz} = resource.key
    chunks = for x <- 0..7, z <- 0..7, do: {rx * 8 + x, rz * 8 + z}
    records = Spawning.generated(resource, chunks)
    assert records != []

    for %{type: type, x: x, y: y, z: z} <- records do
      assert EntityTypes.fetch(type).category == :creature
      assert y == 64.0 and {div(floor(x), 128), div(floor(z), 128)} == {rx, rz}
    end
  end

  test "a pack of wolves takes one variant, of the biome it stands in", %{
    owners: [{key, owner} | _]
  } do
    # The middle of its chunk: a biome is read up to a quart to either side.
    {x, y, z} = centre(key, 56, 72)
    box = {{floor(x) - 8, 48, floor(z) - 8}, {floor(x) + 8, 80, floor(z) + 8}}
    forest = Valimc.Protocol.Data.registry_id("minecraft:worldgen/biome", "minecraft:forest")
    {:ok, _} = Region.fill_biomes(owner, [Grid.chunk_key(x, z)], box, forest, nil)

    records =
      for i <- 0..3 do
        {:ok, body} = Body.spawned("minecraft:wolf", :natural)

        Store.body_record(body, <<i::128>>, {x, y, z})
        |> Map.merge(%{spawn_pack: {:natural, 0}, spawn_order: i, spawn_school: true})
      end

    sections = %{key => Valimc.TestRegion.section(owner)}
    {_, plan} = RegionData.spawn_packs(sections, %{key => {records, [], []}})
    {made, _, _} = plan[key]
    assert length(made) == 4
    assert Enum.uniq(for r <- made, do: r.data.variant) == ["minecraft:woods"]
  end

  test "a pack's zombie horses come with their riders", %{owners: [{key, owner} | _]} do
    at = centre(key, 56, 72)

    records =
      for i <- 0..2 do
        {:ok, body} = Body.spawned("minecraft:zombie_horse", :natural)

        Store.body_record(body, <<i::128>>, at)
        |> Map.merge(%{spawn_pack: {:natural, 0}, spawn_order: i, spawn_school: true})
      end

    sections = %{key => Valimc.TestRegion.section(owner)}
    {_, plan} = RegionData.spawn_packs(sections, %{key => {records, [], []}})
    {made, _, _} = plan[key]
    {horses, riders} = Enum.split_with(made, &(&1.type == "minecraft:zombie_horse"))
    assert length(horses) == 3 and riders != []

    # A zombie with a spear on each.
    for rider <- riders do
      assert rider.type == "minecraft:zombie" and rider.mob.equipment.mainhand != nil
      assert rider.mob.vehicle in Enum.map(horses, & &1.uuid)
    end

    Valimc.TestRegion.replace_section(owner, &RegionData.spawned(&1, made, []))
    store = Valimc.TestRegion.section(owner).entities.store
    for rider <- riders, do: assert({:ok, _} = Store.find(store, rider.uuid))
  end

  test "pack admission preserves leaders across sections and variants and ages over records", %{
    owners: owners
  } do
    [{a, owner_a}, {b, owner_b}] = owners

    sections =
      Map.new(owners, fn {key, owner} ->
        {key, %{Valimc.TestRegion.section(owner) | ai_random: Valimc.Data.JavaRandom.new(13)}}
      end)

    records =
      for {type, pack} <- [{"cod", 0}, {"tropical_fish", 1}, {"axolotl", 2}, {"turtle", 3}],
          i <- 0..3 do
        key = if rem(i, 2) == 0, do: a, else: b
        {:ok, body} = Body.spawned("minecraft:" <> type, :natural)
        record = Store.body_record(body, :crypto.strong_rand_bytes(16), centre(key, 60 + i, 64))

        {key,
         Map.merge(record, %{
           spawn_pack: {:natural, pack},
           spawn_order: pack * 4 + i,
           spawn_school: true
         })}
      end

    plan =
      Enum.reduce(Enum.reverse(records), %{}, fn {key, record}, acc ->
        Map.update(acc, key, {[record], [], []}, fn {r, d, e} ->
          {[record | r], d, e}
        end)
      end)

    {sections, plan} = RegionData.spawn_packs(sections, plan)
    # The batch is finalized exactly once, even when spawned/3 handles it again.
    assert RegionData.spawn_packs(sections, plan) == {sections, plan}

    for {key, owner} <- [{a, owner_a}, {b, owner_b}] do
      {made, _, _} = plan[key]

      Valimc.TestRegion.replace_section(owner, fn resource ->
        RegionData.spawned(%{resource | ai_random: sections[key].ai_random}, made, [])
      end)
    end

    bodies =
      Map.new(
        for {key, record} <- records do
          owner = if key == a, do: owner_a, else: owner_b
          store = Valimc.TestRegion.section(owner).entities.store
          {:ok, {_, id, _}} = Store.find(store, record.uuid)
          entry = store.entries[id]
          body = Valimc.TestBodies.body(entry)
          assert body.mob.finalize == nil
          {:ok, restored} = body |> Body.record() |> Body.restore()
          assert restored.data == body.data
          assert restored.mob.ai.random == body.mob.ai.random
          {record.uuid, Map.put(body, :school, Valimc.TestBodies.school(entry))}
        end
      )

    for pack <- 0..1 do
      members = Enum.filter(records, fn {_, r} -> r.spawn_pack == {:natural, pack} end)
      [{_, leader} | followers] = members
      assert bodies[leader.uuid].school.school == 4

      for {_, follower} <- followers do
        assert bodies[follower.uuid].school.leader == leader.uuid
      end

      if pack == 1 do
        variants = Enum.map(members, fn {_, r} -> bodies[r.uuid].data.variant end)
        assert length(Enum.uniq(variants)) == 1
      end
    end

    axolotls = for {_, r} <- records, r.spawn_pack == {:natural, 2}, do: bodies[r.uuid]
    assert Enum.map(axolotls, & &1.data.age) == [0, 0, -24_000, -24_000]
    assert length(Enum.uniq(Enum.map(axolotls, & &1.data.variant))) <= 2
  end
end
