defmodule Valimc.MinecartTest do
  @moduledoc """
  Minecarts in an owner (VMC-046b2): one a dispenser puts on powered rails
  takes a cow in, crosses into the next section, is felt by a detector rail
  and throws its cow out on an activator rail; a comparator reads a chest
  minecart; a furnace minecart burns its coal and pushes; a fall hurts who
  rides; broken ones drop. Their motion is checked against vanilla by
  `scripts/check_minecarts.exs`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Rails
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Cart, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.Region

  @cart <<1::128>>
  @other <<2::128>>
  @cow <<3::128>>
  @y 70

  setup do
    nonce = System.unique_integer([:positive])
    key = {117_000 + rem(nonce, 333) * 3, 3400}
    base = Path.join(System.tmp_dir!(), "valimc-minecart-#{nonce}")
    TestScope.isolate(key, world_path: base, item_simulation: true, region_ticks: :manual)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(key)
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 40, rz * 128 + 40}
    :ok = TestScope.simulate(owner, key)
    %{key: key, owner: owner, x: x0, z: z0}
  end

  defp set(owner, edits) do
    for part <- Enum.chunk_every(edits, 60) do
      {:ok, observed} = Region.observe_blocks(owner, Enum.map(part, &elem(&1, 0)))
      {:ok, _} = Region.set_blocks(owner, observed.fence, Map.new(part))
    end
  end

  # Rails from `x + from` to `x + to` on stone: `special` gives the ones that
  # are not plain.
  defp track(ctx, from, to, special \\ %{}) do
    cells = for dx <- from..to, dz <- -1..1, do: {{ctx.x + dx, @y - 1, ctx.z + dz}, stone()}
    set(ctx.owner, cells)

    set(
      ctx.owner,
      for dx <- from..to do
        {{ctx.x + dx, @y, ctx.z},
         Map.get(special, dx, Blocks.state("rail", %{"shape" => "east_west"}))}
      end
    )
  end

  defp stone, do: Blocks.default_state("stone")

  defp rail(name),
    do: Blocks.state(name, %{"shape" => "east_west", "powered" => "false"})

  defp put(ctx, type, dx, change \\ & &1, uuid \\ @cart) do
    {:ok, body} = Body.new(type)
    at = {ctx.x + dx + 0.5, @y + 0.0625, ctx.z + 0.5}
    :ok = Region.place_vehicle(ctx.owner, Store.body_record(change.(body), uuid, at))
  end

  defp cow(ctx, dx, uuid \\ @cow) do
    {:ok, cow} = Body.new("minecraft:cow")
    calm = put_in(cow.mob.no_ai, true)
    at = {ctx.x + dx + 0.5, @y + 0.0625, ctx.z + 0.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(calm, uuid, at)])
  end

  defp store(owner), do: Valimc.TestRegion.section(owner).entities.store

  defp entry(owner, uuid \\ @cart) do
    current = store(owner)

    case Store.find(current, uuid) do
      {:ok, {_, id, _}} -> current.entries[id]
      _ -> nil
    end
  end

  defp block(owner, position) do
    {:ok, observed} = Region.observe_blocks(owner, [position])
    observed.blocks[position]
  end

  defp powered?(owner, position),
    do: Map.new(Blocks.properties(block(owner, position)))["powered"] == "true"

  defp step(ctx, ticks), do: {:ok, _} = Region.step(ctx.owner, ticks)

  defp until(ctx, ticks, test) do
    Enum.find(1..ticks, fn _ ->
      step(ctx, 1)
      test.()
    end) || flunk("nothing in #{ticks} ticks")
  end

  defp dropped(owner) do
    for {_, %{stack: stack}} <- store(owner).entries,
        reduce: %{},
        do: (acc -> Map.update(acc, stack.item_id, stack.count, &(&1 + stack.count)))
  end

  # What the cow rides, and its health as clients see it.
  defp riding(owner), do: elem(Body.riding(entry(owner, @cow).body), 1)

  defp health(owner) do
    {values, _, _, _, _, _} = entry(owner, @cow).body.shown
    for({:health, health, _} <- values, do: health) |> hd()
  end

  defp item(name), do: ItemStack.new(name).item_id

  test "a dispensed minecart takes a cow over a detector rail to an activator rail", ctx do
    track(ctx, -2, 14, %{5 => rail("detector_rail"), 9 => rail("activator_rail")})
    dispenser = {ctx.x - 3, @y, ctx.z}
    facing = %{"facing" => "east", "triggered" => "false"}
    set(ctx.owner, [{dispenser, Blocks.state("dispenser", facing)}])

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:ok, held} = Valimc.World.Containers.observe(section.containers, dispenser)
      slots = put_elem(held.slots, 0, ItemStack.new("minecart"))

      {:ok, next, _} =
        Valimc.World.Containers.replace(section.containers, dispenser, held.revision, slots)

      %{section | containers: next}
    end)

    set(ctx.owner, [{{ctx.x - 3, @y + 1, ctx.z}, Blocks.default_state("redstone_block")}])
    step(ctx, 6)

    assert [{id, %{entity: e, body: %{type: "minecraft:minecart"}}}] =
             Enum.filter(store(ctx.owner).entries, &match?({_, %{body: %Body{}}}, &1))

    assert_in_delta e.x, ctx.x - 1.5, 0.15
    assert dropped(ctx.owner) == %{}

    # The way it is pushed, over a powered activator rail at the end.
    set(ctx.owner, [{{ctx.x + 9, @y - 1, ctx.z}, Blocks.default_state("redstone_block")}])
    cow(ctx, 1)
    entity = store(ctx.owner).entries[id].entity

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      put_in(section.entities.store.entries[id].body.velocity, {0.4, 0.0, 0.0})
    end)

    until(ctx, 20, fn -> store(ctx.owner).entries[id].body.passengers != [] end)
    assert [{@cow, _, :mob}] = store(ctx.owner).entries[id].body.passengers
    assert entity.uuid == store(ctx.owner).entries[id].entity.uuid
    detector = {ctx.x + 5, @y, ctx.z}
    refute powered?(ctx.owner, detector)
    until(ctx, 40, fn -> powered?(ctx.owner, detector) end)
    until(ctx, 60, fn -> store(ctx.owner).entries[id].body.passengers == [] end)
    assert store(ctx.owner).entries[id].body.data.damage > 40.0
    assert riding(ctx.owner) == nil
    until(ctx, 40, fn -> not powered?(ctx.owner, detector) end)
  end

  test "a comparator reads the chest minecart on a detector rail, which comes back from its log",
       ctx do
    track(ctx, -2, 2, %{0 => rail("detector_rail")})
    items = for slot <- 0..13, into: %{}, do: {slot, ItemStack.new("stone", 64)}
    comparator = {ctx.x, @y, ctx.z + 1}
    facing = %{"facing" => "north", "mode" => "compare", "powered" => "false"}
    set(ctx.owner, [{comparator, Blocks.state("comparator", facing)}])
    put(ctx, "minecraft:chest_minecart", 0, &put_in(&1.data.items, items))
    step(ctx, 6)
    assert powered?(ctx.owner, {ctx.x, @y, ctx.z}) and powered?(ctx.owner, comparator)

    saved = entry(ctx.owner)
    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    assert entry(owner).body == saved.body and entry(owner).body.data.items == items

    # Killed it leaves itself and what it holds.
    :ok = TestScope.simulate(owner, ctx.key)
    assert {:ok, 1} = Region.kill_entities(owner, [@cart])
    assert dropped(owner)[item("stone")] == 14 * 64
    {:ok, _} = Region.step(owner, 30)
    refute powered?(owner, {ctx.x, @y, ctx.z})
  end

  test "a furnace minecart takes coal, pushes another along and runs out", ctx do
    track(ctx, -4, 30)
    put(ctx, "minecraft:furnace_minecart", 0)
    put(ctx, "minecraft:minecart", 2, & &1, @other)
    from = {ctx.x - 2.0, @y * 1.0, ctx.z + 0.5}
    refused = {:fuel, ItemStack.new("stone"), from}
    assert :refused = Region.ride(ctx.owner, @cart, refused)
    assert :ok = Region.ride(ctx.owner, @cart, {:fuel, ItemStack.new("coal"), from})
    assert %{fuel: 3600, push_x: 2.5} = entry(ctx.owner).body.data
    step(ctx, 40)
    assert entry(ctx.owner).body.data.fuel == 3560
    assert entry(ctx.owner).entity.x > ctx.x + 2.0
    assert entry(ctx.owner, @other).entity.x > entry(ctx.owner).entity.x + 0.9

    id = entry(ctx.owner).entity.entity_id

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      put_in(section.entities.store.entries[id].body.data.fuel, 1)
    end)

    step(ctx, 1)
    assert %{fuel: 0, push_x: +0.0, push_z: +0.0} = entry(ctx.owner).body.data
  end

  test "a minecart that falls hurts its cow, and hits break it into its item", ctx do
    # Not onto a rail, which ends any fall.
    set(ctx.owner, for(dx <- -2..8, dz <- -2..2, do: {{ctx.x + dx, @y - 1, ctx.z + dz}, stone()}))
    {:ok, body} = Body.new("minecraft:minecart")
    at = {ctx.x + 0.5, @y + 12.0, ctx.z + 0.5}
    :ok = Region.place_vehicle(ctx.owner, Store.body_record(body, @cart, at))
    {:ok, cow} = Body.new("minecraft:cow")
    calm = put_in(cow.mob.no_ai, true)
    :ok = Region.drop_items(ctx.owner, [Store.body_record(calm, @cow, at)])
    health = health(ctx.owner)

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:ok, {_, cart, _}} = Store.find(section.entities.store, @cart)
      put_in(section.entities.store.entries[cart].body.velocity, {0.15, 0.0, 0.0})
    end)

    step(ctx, 3)
    assert [{@cow, _, :mob}] = entry(ctx.owner).body.passengers
    until(ctx, 60, fn -> entry(ctx.owner).body.on_ground end)
    step(ctx, 1)
    assert health(ctx.owner) < health

    hit = %{source: %{type: "minecraft:player_attack"}, amount: 3.0}
    {:ok, _} = Region.hurt_entity(ctx.owner, @cart, hit)
    {:ok, _} = Region.hurt_entity(ctx.owner, @cart, hit)
    step(ctx, 1)
    assert entry(ctx.owner) == nil
    assert riding(ctx.owner) == nil
    assert dropped(ctx.owner)[item("minecart")] == 1
  end

  test "a minecart stored before it was modelled gets its data, and its mineshaft's loot" do
    {:ok, body} = Body.new("minecraft:chest_minecart")
    old = ~s({LootTable:"minecraft:chests/abandoned_mineshaft",LootTableSeed:7L})
    record = Body.record(body) |> Map.merge(%{data: %{}, preserved: old})
    assert {:ok, restored} = Body.restore(record)
    assert %{loot_table: "minecraft:chests/abandoned_mineshaft", loot_seed: 7} = restored.data
    assert Map.keys(restored.data) == Map.keys(Cart.data("minecraft:chest_minecart"))
    assert restored.preserved == nil
  end

  test "which blocks are rails and which of them slope" do
    slope = Blocks.state("powered_rail", %{"shape" => "ascending_north"})
    assert Rails.rail?(slope) and Rails.slope?(slope)
    assert Rails.rail?(rail("detector_rail")) and not Rails.slope?(rail("detector_rail"))
    refute Rails.rail?(stone()) or Rails.slope?(stone())
  end
end
