defmodule Valimc.BoatLeadTest do
  @moduledoc """
  Boats on leads in a region owner (VMC-097b): a horse, a fence and another
  boat hold one, it holds a cow, shears and its end leave the leads, and a
  restart keeps them. How a lead pulls is the `boats` stage's.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.TestScope
  alias Valimc.World.Region

  @player <<77::128>>
  @lead ItemTypes.id("minecraft:lead")
  @boat <<1::128>>
  @horse <<2::128>>
  @cow <<3::128>>
  @other <<4::128>>

  setup do
    nonce = System.unique_integer([:positive])
    {rx, rz} = key = {117_500 + rem(nonce, 333) * 3, 3300}
    base = Path.join(System.tmp_dir!(), "valimc-boat-leads-#{nonce}")

    TestScope.isolate(key,
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      random_tick_speed: 0
    )

    {x, z} = {rx * 128 + 64, rz * 128 + 64}

    floor =
      for dx <- -28..28, dz <- -6..6, into: %{} do
        {{x + dx, 63, z + dz}, Blocks.default_state("stone")}
      end

    Valimc.TestDisk.write(base, key, :items, %{records: []})
    Valimc.TestDisk.write(base, key, :blocks, floor)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    owned(%{key: key, x: x + 0.5, z: z + 0.5})
  end

  defp owned(ctx) do
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    :ok = TestScope.simulate(owner, ctx.key)
    Map.put(ctx, :owner, owner)
  end

  defp restart(ctx) do
    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    owned(ctx)
  end

  defp step(ctx, ticks), do: {:ok, _} = Region.step(ctx.owner, ticks)
  defp store(ctx), do: Valimc.TestRegion.section(ctx.owner).entities.store

  defp boat(ctx, uuid, dx, type \\ "minecraft:oak_boat") do
    {:ok, body} = Body.new(type)

    :ok =
      Region.place_vehicle(ctx.owner, Store.body_record(body, uuid, {ctx.x + dx, 64.0, ctx.z}))
  end

  defp mob(ctx, type, uuid, dx) do
    {:ok, body} = Body.new(type)
    body = put_in(body.mob.no_ai, true)
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, uuid, {ctx.x + dx, 64.0, ctx.z})])
  end

  defp entry(ctx, uuid) do
    case Store.find(store(ctx), uuid) do
      {:ok, {_, id, _}} -> store(ctx).entries[id]
      _ -> nil
    end
  end

  defp leash(ctx, uuid), do: Valimc.Entity.Leashes.leash(entry(ctx, uuid).body)
  defp id(ctx, uuid), do: entry(ctx, uuid).entity.entity_id
  defp x(ctx, uuid), do: entry(ctx, uuid).entity.x - ctx.x

  defp leads(ctx) do
    Enum.sum(
      for {_, %{kind: :item, stack: %{item_id: @lead, count: n}}} <- store(ctx).entries, do: n
    )
  end

  defp knots(ctx) do
    for {id, %{body: %{type: "minecraft:leash_knot"}} = e} <- store(ctx).entries,
        do: {id, e.entity.uuid}
  end

  defp request(ctx, item, opts) do
    %{
      item: item && ItemStack.new(item),
      infinite: Keyword.get(opts, :infinite, false),
      player: @player,
      sneaking: Keyword.get(opts, :sneaking, false),
      holder: %{
        id: 70,
        x: ctx.x + Keyword.get(opts, :at, 0.0),
        y: 64.0,
        z: ctx.z + 2.0,
        width: 0.6,
        height: 1.8
      }
    }
  end

  defp use_boat(ctx, uuid, item, opts \\ []),
    do: Region.interact_boat(ctx.owner, uuid, request(ctx, item, opts))

  defp use_mob(ctx, uuid, item, opts),
    do: Region.interact_entity(ctx.owner, uuid, request(ctx, item, opts))

  defp hold_by_horse(ctx) do
    mob(ctx, "minecraft:horse", @horse, -3.0)
    boat(ctx, @boat, 0.0)
    step(ctx, 1)
    assert {:ok, %{hand: {:use, 1}, swing: true}} = use_boat(ctx, @boat, "lead")
    assert %{holder: {:player, @player}, id: 70} = leash(ctx, @boat)
    assert {:ok, %{hand: :keep, swing: true}} = use_mob(ctx, @horse, nil, sneaking: true)
    held(ctx, @boat, @horse)
  end

  defp held(ctx, uuid, holder) do
    assert %{holder: {:mob, ^holder}, restored: false, id: link} = leash(ctx, uuid)
    assert link == id(ctx, holder)
  end

  test "its holder pulls a boat along, and one too far away loses it", ctx do
    hold_by_horse(ctx)
    step(ctx, 1)
    step(ctx, 20)
    # Near, it lies still.
    assert_in_delta x(ctx, @boat), 0.0, 0.01
    held(ctx, @boat, @horse)

    :ok = Region.move_entity(ctx.owner, @horse, {ctx.x - 9.0, 64.0, ctx.z}, nil)
    step(ctx, 40)
    assert x(ctx, @boat) < -1.0
    held(ctx, @boat, @horse)

    :ok = Region.move_entity(ctx.owner, @horse, {ctx.x + 25.0, 64.0, ctx.z}, nil)
    step(ctx, 1)
    assert leash(ctx, @boat) == nil
    assert leads(ctx) == 1
  end

  test "a restart keeps a boat's lead, and one whose holder never comes drops", ctx do
    hold_by_horse(ctx)
    ctx = restart(ctx)
    assert %{restored: true} = leash(ctx, @boat)
    step(ctx, 2)
    held(ctx, @boat, @horse)
    assert {:ok, 1} = Region.kill_entities(ctx.owner, [@horse])
    step(ctx, 40)
    assert leash(ctx, @boat) == nil
    assert leads(ctx) == 1

    # A player's lead over a restart, who does not come back.
    assert {:ok, _} = use_boat(ctx, @boat, "lead")
    ctx = restart(ctx)
    step(ctx, 95)
    assert %{restored: true} = leash(ctx, @boat)
    step(ctx, 10)
    assert leash(ctx, @boat) == nil
    assert leads(ctx) == 2
  end

  test "a player takes a lead back, one who builds without the item", ctx do
    boat(ctx, @boat, 0.0)
    step(ctx, 1)
    assert :pass = use_boat(ctx, @boat, "lead", at: 13.5)
    assert {:ok, %{hand: {:use, 1}}} = use_boat(ctx, @boat, "lead")
    assert {:ok, %{hand: :keep}} = use_boat(ctx, @boat, nil)
    assert leash(ctx, @boat) == nil
    assert leads(ctx) == 1
    assert {:ok, %{hand: {:use, 1}}} = use_boat(ctx, @boat, "lead", infinite: true)
    assert {:ok, %{hand: :keep}} = use_boat(ctx, @boat, nil, infinite: true)
    assert leads(ctx) == 1
    assert :pass = use_boat(ctx, @boat, nil)
    assert :pass = use_boat(ctx, @boat, "shears")
  end

  test "a fence holds a boat over a restart, and its knot goes with the boat", ctx do
    fence = {floor(ctx.x) + 3, 64, floor(ctx.z)}
    {:ok, observed} = Region.observe_blocks(ctx.owner, [fence])

    {:ok, _} =
      Region.set_blocks(ctx.owner, observed.fence, %{fence => Blocks.default_state("oak_fence")})

    boat(ctx, @boat, 0.0)
    step(ctx, 1)
    assert {:ok, _} = use_boat(ctx, @boat, "lead")

    grant = %{
      kind: :open,
      mode: :survival,
      eye: {ctx.x + 1.0, 65.62, ctx.z + 1.0},
      expires: System.monotonic_time(:millisecond) + 5000,
      hand: :main,
      player: @player,
      secondary: false,
      main: false,
      off: false
    }

    assert Region.menu(ctx.owner, self(), fence, grant) == :swing
    assert [{knot, _}] = knots(ctx)
    assert %{holder: {:knot, ^fence}, id: ^knot} = leash(ctx, @boat)
    step(ctx, 5)

    ctx = restart(ctx)
    step(ctx, 3)
    assert [{knot, uuid}] = knots(ctx)
    assert %{holder: {:knot, ^fence}, id: ^knot, restored: false} = leash(ctx, @boat)

    # The knot gives it back, and takes it again.
    assert {:ok, _} = Region.interact_knot(ctx.owner, uuid, request(ctx, nil, []))
    assert %{holder: {:player, @player}} = leash(ctx, @boat)
    assert knots(ctx) == []
    assert Region.menu(ctx.owner, self(), fence, grant) == :swing
    assert [_] = knots(ctx)
    assert leads(ctx) == 0

    hit = %{source: Valimc.Living.DamageSource.new(:generic_kill), amount: 1000.0, attacker: nil}
    {:ok, _} = Region.hurt_entity(ctx.owner, @boat, hit)
    step(ctx, 1)
    assert entry(ctx, @boat) == nil
    assert knots(ctx) == []
    assert leads(ctx) == 1
  end

  test "a boat holds a cow and another boat, and shears cut all three leads", ctx do
    hold_by_horse(ctx)
    mob(ctx, "minecraft:cow", @cow, 3.0)
    boat(ctx, @other, 6.0, "minecraft:bamboo_chest_raft")
    step(ctx, 1)
    assert {:ok, _} = use_mob(ctx, @cow, "lead", at: 2.0)
    assert {:ok, _} = use_boat(ctx, @other, "lead", at: 2.0)
    assert {:ok, %{hand: :keep, swing: true}} = use_boat(ctx, @boat, nil, sneaking: true)

    for uuid <- [@cow, @other], do: held(ctx, uuid, @boat)
    held(ctx, @boat, @horse)
    step(ctx, 20)
    for uuid <- [@cow, @other], do: held(ctx, uuid, @boat)

    ctx = restart(ctx)
    step(ctx, 5)
    for uuid <- [@cow, @other], do: held(ctx, uuid, @boat)

    assert {:ok, %{hand: {:wear, 1}, swing: false}} = use_boat(ctx, @boat, "shears")
    step(ctx, 1)
    for uuid <- [@cow, @other, @boat], do: assert(leash(ctx, uuid) == nil)
    assert leads(ctx) == 3
  end

  test "a killed boat leaves its lead and lets the one it holds go", ctx do
    hold_by_horse(ctx)
    boat(ctx, @other, 6.0)
    step(ctx, 1)
    assert {:ok, _} = use_boat(ctx, @other, "lead", at: 2.0)
    assert {:ok, _} = use_boat(ctx, @boat, nil, sneaking: true)
    assert {:ok, 1} = Region.kill_entities(ctx.owner, [@boat])
    assert leads(ctx) == 1
    step(ctx, 1)
    assert leash(ctx, @other) == nil
    assert leads(ctx) == 2
  end

  test "a happy ghast shows that it holds a boat", ctx do
    {:ok, body} = Body.new("minecraft:happy_ghast")
    body = put_in(body.mob.no_ai, true)
    at = {ctx.x, 70.0, ctx.z}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, @horse, at)])
    boat(ctx, @boat, 0.0)
    step(ctx, 1)
    assert {:ok, _} = use_boat(ctx, @boat, "lead")
    assert {:ok, _} = use_mob(ctx, @horse, nil, sneaking: true)
    held(ctx, @boat, @horse)
    step(ctx, 3)
    assert entry(ctx, @horse).body.data[:leash_holder] == true
  end
end
