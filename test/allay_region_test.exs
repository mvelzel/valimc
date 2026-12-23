defmodule Valimc.AllayRegionTest do
  @moduledoc """
  Allays in a region owner (VMC-043l2): what one is given, collects, delivers
  to a note block and drops, over a restart, and dancing and doubling by a
  jukebox. How it flies and thinks is the `allay` stage's.
  """
  use ExUnit.Case, async: false
  alias Valimc.Blocks.Jukebox
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{GameEvents, GameRules, Region}

  @allay <<48::128>>
  @player <<1::64, 7::64>>

  setup do
    nonce = System.unique_integer([:positive])
    key = {79_000 + rem(nonce, 111) * 9, 3111}
    base = Path.join(System.tmp_dir!(), "valimc-allay-#{nonce}")

    TestScope.isolate([key],
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      random_tick_speed: 0
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 64, rz * 128 + 64}

    floor =
      for x <- (x0 - 20)..(x0 + 20),
          z <- (z0 - 20)..(z0 + 20),
          into: %{},
          do: {{x, 63, z}, Blocks.default_state("stone")}

    Valimc.TestDisk.write(base, key, :blocks, floor)
    {:ok, owner} = Valimc.TestWorld.item_owner(key)

    on_exit(fn ->
      GameRules.set(:mob_drops, true)
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    ctx = %{key: key, owner: owner, at: {x0, z0}}
    step(ctx, 1)
    {:ok, body} = Body.spawned("minecraft:allay", :command)
    :ok = Region.drop_items(owner, [Store.body_record(body, @allay, {x0 + 0.5, 64.0, z0 + 0.5})])
    step(ctx, 1)
    ctx
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp set(ctx, edits) do
    {:ok, observed} = Region.observe_blocks(ctx.owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, edits)
  end

  defp entries(ctx), do: Map.values(Valimc.TestRegion.section(ctx.owner).entities.store.entries)
  defp allays(ctx), do: Enum.filter(entries(ctx), &(&1.kind == :mob))
  defp allay(ctx), do: Enum.find(allays(ctx), &(&1.entity.uuid == @allay))
  defp body(ctx), do: Valimc.TestBodies.body(allay(ctx))

  defp until(ctx, fun, by, limit, taken \\ 0) do
    cond do
      fun.() ->
        taken

      taken >= limit ->
        flunk("not within #{limit} ticks")

      true ->
        step(ctx, by)
        until(ctx, fun, by, limit, taken + by)
    end
  end

  defp use_on(ctx, item, hand \\ :main) do
    {x, z} = ctx.at
    holder = %{id: 7, x: x + 2.5, y: 64.0, z: z + 0.5, width: 0.6, height: 1.8}
    request = %{item: item, infinite: false, player: @player, holder: holder, hand: hand}
    Region.interact_entity(ctx.owner, @allay, request)
  end

  defp lay(ctx, stack, dx, dz) do
    {x, z} = ctx.at
    motion = %Valimc.Entity.ItemMotionState{}

    record = %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x + dx + 0.5,
      y: 64.0,
      z: z + dz + 0.5,
      stack: stack,
      motion: motion
    }

    :ok = Region.drop_items(ctx.owner, [record])
  end

  defp lying(ctx, id),
    do: Enum.filter(entries(ctx), &match?(%{kind: :item, stack: %{item_id: ^id}}, &1))

  defp carried(ctx) do
    case body(ctx).data.inventory do
      [%{count: n}] -> n
      _ -> 0
    end
  end

  # Run in the group's process, as everything that raises an event does.
  defp emit(ctx, event, cell) do
    {pid, _} = ctx.owner

    :sys.replace_state(pid, fn state ->
      GameEvents.emit_at(event, cell)
      state
    end)
  end

  test "given a cookie it collects cookies, brings them to a note block and gives all back",
       ctx do
    cookie = ItemStack.new("cookie")
    id = cookie.item_id
    given = sound("entity.allay.item_given")

    assert {:ok, %{hand: {:use, 1}, others: {^given, "neutral", 2.0, 1.0, :animal}}} =
             use_on(ctx, %{cookie | count: 5})

    assert %{data: %{liked: @player}, mob: %{equipment: %{mainhand: %{count: 1}}}} = body(ctx)
    # Its hand is full, and an empty off hand takes nothing.
    assert use_on(ctx, cookie) == :pass
    assert use_on(ctx, nil, :off) == :pass

    lay(ctx, %{cookie | count: 6}, 5, 4)
    lay(ctx, ItemStack.new("stick"), 4, 4)
    until(ctx, fn -> carried(ctx) == 6 end, 5, 600)
    assert lying(ctx, id) == []
    assert [_] = lying(ctx, ItemStack.new("stick").item_id)

    # What it carries and whom it likes outlive a restart.
    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    ctx = %{ctx | owner: owner}
    step(ctx, 1)
    assert carried(ctx) == 6
    assert body(ctx).data.liked == @player

    {x, z} = ctx.at
    note = {x - 3, 64, z - 2}
    set(ctx, %{note => Blocks.default_state("note_block")})
    step(ctx, 2)

    until(
      ctx,
      fn ->
        emit(ctx, :note_block_play, note)
        body(ctx).data.note_block != nil
      end,
      2,
      60
    )

    assert {_, ^note} = body(ctx).data.note_block
    until(ctx, fn -> carried(ctx) < 6 end, 1, 400)
    assert [%{motion: %{thrower: @allay}} | _] = lying(ctx, id)
    until(ctx, fn -> carried(ctx) == 0 end, 1, 200)
    lain = lying(ctx, id)
    assert lain |> Enum.map(& &1.stack.count) |> Enum.sum() == 6

    assert Enum.all?(
             lain,
             &(abs(&1.entity.x - (x - 2.5)) < 5 and abs(&1.entity.z - (z - 1.5)) < 5)
           )

    # It collects them again after a pause; an empty hand takes the one back
    # and it drops the others.
    until(ctx, fn -> carried(ctx) > 0 end, 5, 900)
    taken = sound("entity.allay.item_taken")
    total = fn -> carried(ctx) + (lying(ctx, id) |> Enum.map(& &1.stack.count) |> Enum.sum()) end
    assert total.() == 6

    assert {:ok, %{hand: {:give, %{item_id: ^id, count: 1}}, others: {^taken, _, _, _, _}}} =
             use_on(ctx, nil)

    step(ctx, 1)
    assert carried(ctx) == 0
    assert total.() == 6
    assert %{data: %{liked: nil}, mob: %{equipment: equipment}} = body(ctx)
    assert equipment[:mainhand] == nil
  end

  test "it dances by a jukebox and a shard then makes two of it", ctx do
    {x, z} = ctx.at
    box = {x + 2, 64, z + 2}
    set(ctx, %{box => Jukebox.with_record(false)})
    step(ctx, 1)
    shard = ItemStack.new("amethyst_shard", 3)
    disc = ItemStack.new("music_disc_13")

    assert {:consumed, _} = use_box(ctx, box, disc)
    until(ctx, fn -> body(ctx).data.dancing end, 1, 45)
    assert body(ctx).data.jukebox == box

    assert {:ok, %{hand: {:use, 1}, swing: false}} = use_on(ctx, shard)
    step(ctx, 1)
    assert [one, two] = Enum.map(allays(ctx), &Valimc.TestBodies.body/1)
    assert one.data.duplication in 5990..6000 and two.data.duplication in 5990..6000
    assert Enum.sort([one.mob.persistent, two.mob.persistent]) == [false, true]

    # Not again: the shard is an item like any other.
    assert {:ok, _} = use_on(ctx, shard)
    assert length(allays(ctx)) == 2
    assert %{mob: %{equipment: %{mainhand: %{count: 1}}}} = body(ctx)

    # Used again, the jukebox gives its disc back and stops.
    use_box(ctx, box, nil)

    until(
      ctx,
      fn -> not Enum.any?(allays(ctx), &Valimc.TestBodies.body(&1).data.dancing) end,
      1,
      25
    )
  end

  test "killed, it drops all it carries even without mob drops", ctx do
    cookie = ItemStack.new("cookie")
    assert {:ok, _} = use_on(ctx, cookie)
    lay(ctx, %{cookie | count: 4}, 2, 1)
    until(ctx, fn -> carried(ctx) == 4 end, 5, 600)
    :ok = GameRules.set(:mob_drops, false)
    Region.kill_entities(ctx.owner, [@allay])
    step(ctx, 2)
    # The one it held and the four it carried.
    assert lying(ctx, cookie.item_id) |> Enum.map(& &1.stack.count) |> Enum.sum() == 5
  end

  defp use_box(ctx, {x, _, z} = box, item) do
    Region.menu(ctx.owner, self(), box, %{
      kind: :open,
      mode: :survival,
      eye: {x + 0.5, 65.6, z + 2.5},
      expires: Valimc.TestRegion.grant_expires(),
      hand: :main,
      secondary: false,
      main: true,
      off: false,
      item: item && item.item_id,
      held: item
    })
  end

  defp sound(name),
    do: :json.decode(File.read!("priv/registry/ai_facts.json"))["sounds"]["minecraft:" <> name]
end
