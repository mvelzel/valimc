defmodule Valimc.MobLeadRegionTest do
  @moduledoc """
  Leads from mob to mob in a region owner (VMC-043n4): a sneaking player ties
  the mobs it leads to another, shears cut all that hangs on one, and a lead
  holds over a section's border, a border crossed, an unloaded holder and a
  restart. How the lead pulls is the `mob_leads` stage's.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.TestScope
  alias Valimc.World.{Containers, Region}

  @player <<77::128>>
  @lead ItemTypes.id("minecraft:lead")

  setup do
    nonce = System.unique_integer([:positive])
    key = {83_000 + rem(nonce, 111) * 9, 3151}
    {rx, rz} = key
    east = {rx + 1, rz}
    base = Path.join(System.tmp_dir!(), "valimc-leads-#{nonce}")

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
          {{x, 63, z}, Blocks.default_state("stone")}
        end

      Valimc.TestDisk.write(base, side, :items, %{records: []})
      Valimc.TestDisk.write(base, side, :blocks, floor)
    end

    on_exit(fn ->
      for k <- [key, east], {pid, _} <- Valimc.TestWorld.registered(k), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    ctx = join(%{key: key, east: east, border: x0, z: z0})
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

  defp step(ctx, ticks) do
    TestScope.simulate(ctx.pid, ctx.key)
    {:ok, _} = Region.step({ctx.pid, nil}, ticks)
  end

  defp store(ctx, key), do: Valimc.TestRegion.section(ctx.pid, key).entities.store

  # A mob at `dx` blocks from the border, still unless `moves`.
  defp put(ctx, type, dx, uuid, opts \\ []) do
    {:ok, body} = Body.new("minecraft:" <> type)
    body = put_in(body.mob.no_ai, not Keyword.get(opts, :moves, false))

    body = %{
      body
      | mob: Map.merge(body.mob, Map.new(Keyword.get(opts, :mob, []))),
        data: Map.merge(body.data, Map.new(Keyword.get(opts, :data, [])))
    }

    owner = if dx < 0, do: ctx.owner, else: ctx.beyond
    at = {ctx.border + dx, Keyword.get(opts, :y, 64.0), ctx.z + Keyword.get(opts, :dz, 0.5)}
    :ok = Region.drop_items(owner, [Store.body_record(body, uuid, at)])
    uuid
  end

  defp find(ctx, uuid) do
    Enum.find_value(Region.sections(ctx.pid), fn key ->
      case Store.find(store(ctx, key), uuid) do
        {:ok, {_, id, _}} -> {key, id, store(ctx, key).entries[id]}
        _ -> nil
      end
    end)
  end

  defp leash(ctx, uuid), do: elem(find(ctx, uuid), 2).body.leash
  defp id(ctx, uuid), do: elem(find(ctx, uuid), 1)

  defp leads(ctx), do: leads_in(ctx, ctx.key) ++ leads_in(ctx, ctx.east)

  defp leads_in(ctx, key) do
    for {_, %{kind: :item, stack: %{item_id: @lead}, entity: e}} <- store(ctx, key).entries,
        do: e.x - ctx.border
  end

  defp use_on(ctx, uuid, item, opts \\ []) do
    {key, _, _} = find(ctx, uuid)
    owner = if key == ctx.key, do: ctx.owner, else: ctx.beyond
    x = ctx.border + Keyword.get(opts, :at, 0.0)

    Region.interact_entity(owner, uuid, %{
      item: item && ItemStack.new(item),
      infinite: false,
      player: @player,
      sneaking: Keyword.get(opts, :sneaking, false),
      holder: %{id: 70, x: x, y: 64.0, z: ctx.z + 1.5, width: 0.6, height: 1.8}
    })
  end

  defp tied(ctx, held, holder) do
    assert %{holder: {:mob, ^holder}, restored: false, id: link} = leash(ctx, held)
    assert link == id(ctx, holder)
  end

  defp tie(ctx, held, holder) do
    assert {:ok, %{hand: {:use, 1}}} = use_on(ctx, held, "lead")
    assert {:ok, %{hand: :keep, swing: true}} = use_on(ctx, holder, nil, sneaking: true)
    tied(ctx, held, holder)
  end

  test "sneaking ties the mobs a player leads to one that takes a lead itself", ctx do
    horse = put(ctx, "horse", -4.5, <<1::128>>)
    cow = put(ctx, "cow", -2.5, <<2::128>>)
    # Over the border, and out of reach of the horse.
    pig = put(ctx, "pig", 2.5, <<3::128>>)
    far = put(ctx, "sheep", 9.5, <<4::128>>)
    calf = put(ctx, "cow", -6.5, <<5::128>>, data: [age: -20_000])
    zombie = put(ctx, "zombie", -8.5, <<6::128>>)
    step(ctx, 1)

    for uuid <- [cow, pig],
        do: assert({:ok, %{hand: {:use, 1}}} = use_on(ctx, uuid, "lead"))

    assert {:ok, %{hand: {:use, 1}}} = use_on(ctx, far, "lead", at: 5.0)

    # Not to a young one, nor to a monster, nor without sneaking.
    for {uuid, sneaking} <- [{calf, true}, {zombie, true}, {horse, false}] do
      use_on(ctx, uuid, nil, sneaking: sneaking)
      for led <- [cow, pig, far], do: assert(%{holder: {:player, @player}} = leash(ctx, led))
    end

    assert {:ok, %{hand: :keep, swing: true, others: nil}} =
             use_on(ctx, horse, "lead", sneaking: true)

    tied(ctx, cow, horse)
    tied(ctx, pig, horse)
    assert %{holder: {:player, @player}} = leash(ctx, far)
    assert leash(ctx, horse) == nil

    assert leads(ctx) == []

    # Each is seen to be held.
    step(ctx, 1)

    for uuid <- [cow, pig] do
      assert {_, _, _, link, _, _} = elem(find(ctx, uuid), 2).body.shown
      assert link == id(ctx, horse)
    end
  end

  test "shears cut a mob's own lead and those of all it holds", ctx do
    horse = put(ctx, "horse", -1.5, <<1::128>>)
    cow = put(ctx, "cow", -3.5, <<2::128>>)
    pig = put(ctx, "pig", 2.5, <<3::128>>)
    step(ctx, 1)
    tie(ctx, cow, horse)
    tie(ctx, pig, horse)
    assert {:ok, %{hand: {:use, 1}}} = use_on(ctx, horse, "lead")

    assert {:ok, %{hand: {:wear, 1}, swing: false}} = use_on(ctx, horse, "shears")
    for uuid <- [horse, cow, pig], do: assert(leash(ctx, uuid) == nil)
    step(ctx, 1)
    assert [a, b, c] = Enum.sort(leads(ctx))
    assert_in_delta a, -3.5, 0.5
    assert_in_delta b, -1.5, 0.5
    assert_in_delta c, 2.5, 0.5
    assert {:ok, %{hand: :keep, swing: false}} = use_on(ctx, horse, "shears")
  end

  test "a lead holds over a section's border, pulls there, and breaks", ctx do
    horse = put(ctx, "horse", -1.5, <<1::128>>)
    pig = put(ctx, "pig", 1.5, <<3::128>>, moves: true)
    step(ctx, 1)
    tie(ctx, pig, horse)
    step(ctx, 40)
    tied(ctx, pig, horse)

    # Pulled: its holder is moved off, and it comes after, over the border.
    move(ctx, horse, -10.0)

    assert Enum.any?(1..100, fn _ ->
             step(ctx, 5)
             match?({key, _, _} when key == ctx.key, find(ctx, pig))
           end)

    tied(ctx, pig, horse)

    # And the holder over the border from it.
    move(ctx, pig, -2.0)
    move(ctx, horse, 3.0)
    step(ctx, 3)
    assert elem(find(ctx, horse), 0) == ctx.east
    tied(ctx, pig, horse)

    move(ctx, horse, 20.0)
    step(ctx, 1)
    assert leash(ctx, pig) == nil
    assert [_] = leads(ctx)
  end

  test "a holder in the next section that dies lets go", ctx do
    horse = put(ctx, "horse", -1.5, <<1::128>>)
    pig = put(ctx, "pig", 1.5, <<3::128>>)
    step(ctx, 1)
    tie(ctx, pig, horse)
    hit = %{source: Valimc.Living.DamageSource.new(:generic_kill), amount: 1000.0, attacker: nil}
    Region.hurt_entity(ctx.owner, horse, hit)
    step(ctx, 1)
    assert leash(ctx, pig) == nil
    assert [_] = leads(ctx)
  end

  test "a happy ghast shows that it holds a horse, over a border too", ctx do
    ghast = put(ctx, "happy_ghast", -1.0, <<1::128>>, y: 70.0)
    horse = put(ctx, "horse", 1.5, <<2::128>>)
    cow = put(ctx, "cow", -3.5, <<3::128>>)
    step(ctx, 1)
    holds = fn -> elem(find(ctx, ghast), 2).body.data[:leash_holder] == true end

    # One lead alone does not show.
    tie(ctx, cow, ghast)
    step(ctx, 3)
    refute holds.()

    tie(ctx, horse, ghast)
    step(ctx, 3)
    assert holds.()
    step(ctx, 20)
    assert holds.()
    assert {:ok, %{hand: {:wear, 1}}} = use_on(ctx, ghast, "shears")
    step(ctx, 7)
    refute holds.()
  end

  test "a restart keeps leads, whichever section comes first", ctx do
    horse = put(ctx, "horse", -1.5, <<1::128>>)
    pig = put(ctx, "pig", 1.5, <<3::128>>)
    cow = put(ctx, "cow", -3.5, <<4::128>>)
    step(ctx, 1)
    tie(ctx, pig, horse)
    tie(ctx, cow, pig)
    step(ctx, 5)

    :ok = Region.flush(ctx.pid)
    TestScope.kill(ctx.pid)
    ctx = join(ctx)
    step(ctx, 2)
    tied(ctx, pig, horse)
    tied(ctx, cow, pig)
    step(ctx, 120)
    tied(ctx, pig, horse)
    assert leads(ctx) == []
  end

  test "a saved lead whose holder never comes drops after five seconds", ctx do
    leash = %{holder: {:player, <<99::128>>}, id: nil, momentum: 0.0, restored: true}
    pig = put(ctx, "pig", 1.5, <<3::128>>, mob: [leash: leash])
    step(ctx, 95)
    assert %{restored: true} = leash(ctx, pig)
    step(ctx, 10)
    assert leash(ctx, pig) == nil
    assert [_] = leads(ctx)
  end

  test "one that rides gets off as it is put on a lead", ctx do
    {:ok, boat} = Body.new("minecraft:oak_boat")
    at = {ctx.border - 3.5, 64.0, ctx.z + 0.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(boat, <<9::128>>, at)])
    pig = put(ctx, "pig", -3.5, <<3::128>>)
    step(ctx, 1)
    assert :ok = Region.ride(ctx.owner, <<9::128>>, {:mount, pig})
    step(ctx, 2)
    assert {_, _, _, _, _, vehicle} = elem(find(ctx, pig), 2).body.shown
    assert vehicle == id(ctx, <<9::128>>)
    assert {:ok, %{hand: {:use, 1}}} = use_on(ctx, pig, "lead")
    assert {_, _, _, 70, _, nil} = elem(find(ctx, pig), 2).body.shown
    assert elem(find(ctx, <<9::128>>), 2).body.passengers == []
  end

  test "a lead waits for a holder whose section is unloaded, and finds it again", ctx do
    TestScope.isolate([ctx.key, ctx.east], region_unload_delay_ms: 0)
    pig = put(ctx, "pig", -1.5, <<3::128>>)
    horse = put(ctx, "horse", 1.5, <<1::128>>)
    step(ctx, 1)
    tie(ctx, pig, horse)
    step(ctx, 2)

    :ok = Region.ticket(ctx.beyond, ctx.east, :forced, [])

    # A section goes at the end of a tick of the clock, not of a step.
    assert Valimc.TestWait.until(fn ->
             send(ctx.pid, {:tick, :sys.get_state(ctx.pid).tick_clock.token})
             Region.sections(ctx.pid) == [ctx.key]
           end)

    step(ctx, 150)
    assert %{holder: {:mob, ^horse}} = leash(ctx, pig)
    assert {ctx.key, []} == {elem(find(ctx, pig), 0), leads_in(ctx, ctx.key)}

    TestScope.isolate([ctx.key, ctx.east], region_unload_delay_ms: 60_000)
    ctx = join(ctx)
    step(ctx, 2)
    tied(ctx, pig, horse)
    assert leads(ctx) == []
  end

  test "a dispenser's shears cut all that hangs on what stands before it", ctx do
    horse = put(ctx, "horse", -4.5, <<1::128>>)
    cow = put(ctx, "cow", -2.5, <<2::128>>)
    pig = put(ctx, "pig", 2.5, <<3::128>>)
    step(ctx, 1)
    for uuid <- [cow, pig], do: tie(ctx, uuid, horse)

    at = {ctx.border - 6, 64, ctx.z}
    set(ctx.owner, %{at => Blocks.state("dispenser", %{"facing" => "east"})})

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:ok, entry} = Containers.observe(section.containers, at)
      slots = put_elem(entry.slots, 0, ItemStack.new("shears"))
      {:ok, containers, _} = Containers.replace(section.containers, at, entry.revision, slots)
      %{section | containers: containers}
    end)

    set(ctx.owner, %{{ctx.border - 6, 65, ctx.z} => Blocks.default_state("redstone_block")})
    step(ctx, 8)
    for uuid <- [cow, pig], do: assert(leash(ctx, uuid) == nil)
    assert [_, _] = leads(ctx)
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  # Moves a mob to `dx` blocks from the border, as a teleport does.
  defp move(ctx, uuid, dx) do
    {key, _, _} = find(ctx, uuid)
    owner = if key == ctx.key, do: ctx.owner, else: ctx.beyond
    place = {ctx.border + dx, 64.0, ctx.z + 0.5}
    assert :ok = Region.move_entity(owner, uuid, place, nil)
  end
end
