defmodule Valimc.TrialsRegionTest do
  @moduledoc """
  A trial spawner in a region owner (VMC-034u): a trial under way outlives a
  crash and its section's move to another group, with the mobs that count for it
  on both sides of a section's border, and pays when they are dead; and a vault
  that pays (VMC-034v) goes on after both. What they do tick by tick is the
  stages' `trial_spawners` and `vaults`, what players see of them in
  `Valimc.TrialsConnectionTest`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Entity.{Body, OminousItemSpawner, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.Text.{Reader, Snbt}
  alias Valimc.{TestRegion, TestScope, TestWait, TestWorld}
  alias Valimc.World.{BlockEntities, Region}

  @hero <<0x5E::128>>

  setup do
    nonce = System.unique_integer([:positive])
    key = {112_000 + rem(nonce, 111) * 9, 3163}
    {rx, rz} = key
    east = {rx + 1, rz}
    base = Path.join(System.tmp_dir!(), "valimc-trials-#{nonce}")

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
      for k <- [key, east], {pid, _} <- TestWorld.registered(k), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    join(%{key: key, east: east, at: {x0 - 1, 64, z0}})
  end

  # Both sections in one group.
  defp join(ctx) do
    {:ok, {pid, _} = owner} = TestWorld.item_owner(ctx.key)
    {:ok, {other, epoch}} = TestWorld.item_owner(ctx.east)

    if other != pid do
      {:ok, [_]} = Region.hand_over(other, pid)
      TestWait.until(fn -> match?({^pid, _, _}, TestWorld.lookup(ctx.east)) end)
    end

    Map.merge(ctx, %{pid: pid, owner: owner, beyond: {pid, epoch}})
  end

  defp step(ctx, ticks) do
    for side <- [ctx.key, ctx.east], do: TestScope.simulate(ctx.pid, side)

    for n <- Enum.chunk_every(1..ticks, 200),
        do: {:ok, _} = Region.step({ctx.pid, nil}, length(n))
  end

  # The section's store may be planning: it is asked again.
  defp until(ctx, ticks, fun) do
    Enum.reduce_while(1..ticks, nil, fn _, _ ->
      step(ctx, 1)
      if value = fun.(), do: {:halt, value}, else: {:cont, nil}
    end) || flunk("nothing in #{ticks} ticks: #{inspect({state(ctx), fields(ctx)})}")
  end

  defp place(ctx, name \\ "trial_spawner", state, text) do
    block = Blocks.state(name, %{"#{name}_state" => state})
    {:ok, observed} = Region.observe_blocks(ctx.owner, [ctx.at])
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, %{ctx.at => block})
    {tag, _} = Snbt.parse_compound(Reader.new(text))
    {:ok, nbt} = BlockEntities.encode_nbt(tag)
    type = Types.type_named("minecraft:" <> name)
    {:ok, :applied} = Region.put_block_entities(ctx.owner, %{ctx.at => {type, nbt}})
  end

  defp state(ctx) do
    {:ok, %{blocks: blocks}} = Region.observe_blocks(ctx.owner, [ctx.at])
    properties = Map.new(Blocks.properties(blocks[ctx.at]))
    properties["trial_spawner_state"] || properties["vault_state"]
  end

  # What is saved of it.
  defp fields(ctx) do
    entities = TestRegion.section(ctx.owner).block_entities
    {:ok, {:compound, fields}} = NBT.read(entities.entries[ctx.at].nbt)
    fields
  end

  defp counted(ctx) do
    case fields(ctx)["current_mobs"] do
      nil -> []
      list -> Enum.sort(for({:int_array, uuid} <- NBT.items(list), do: uuid))
    end
  end

  defp entries(ctx, fun) do
    for owner <- [ctx.owner, ctx.beyond],
        {_, entry} <- TestRegion.section(owner).entities.store.entries,
        fun.(entry),
        do: entry
  end

  defp husks(ctx) do
    ctx
    |> entries(&match?(%{body: %{type: "minecraft:husk", alive: true}}, &1))
    |> Enum.map(& &1.entity.uuid)
    |> Enum.sort()
  end

  # Its group crashes; what reached the log is what goes on.
  defp crash(ctx) do
    :ok = Region.flush(ctx.pid)
    TestScope.kill(ctx.pid)
    join(ctx)
  end

  # Its section moves to another group and back.
  defp move(ctx) do
    {:ok, away, [_]} = Region.split(ctx.pid, :overworld, [ctx.key])
    TestWait.until(fn -> match?({^away, _, _}, TestWorld.lookup(ctx.key)) end)
    {:ok, [_]} = Region.hand_over(away, ctx.pid)
    join(ctx)
  end

  test "a trial goes on after a crash and a move, and pays once its mobs are dead", ctx do
    place(ctx, "active", """
    {normal_config:{spawn_range:3,total_mobs:3f,simultaneous_mobs:3f,ticks_between_spawn:1,
      spawn_potentials:[{weight:1,data:{entity:{id:"minecraft:husk",NoAI:1b}}}],
      loot_tables_to_eject:[{weight:1,data:"minecraft:spawners/trial_chamber/key"}]},
     registered_players:[[I;0,0,0,94]],target_cooldown_length:90}
    """)

    until(ctx, 600, fn -> length(counted(ctx)) == 3 end)
    mobs = counted(ctx)
    until(ctx, 20, fn -> husks(ctx) == mobs end)
    assert fields(ctx)["total_mobs_spawned"] == {:int, 3}

    ctx = crash(ctx)
    step(ctx, 100)
    assert {counted(ctx), husks(ctx), state(ctx)} == {mobs, mobs, "active"}

    ctx = move(ctx)
    step(ctx, 10)
    assert {counted(ctx), husks(ctx)} == {mobs, mobs}

    for owner <- [ctx.owner, ctx.beyond], do: Region.kill_entities(owner, mobs)
    until(ctx, 10, fn -> state(ctx) == "waiting_for_reward_ejection" end)
    assert fields(ctx)["registered_players"] == NBT.list([{:int_array, @hero}])
    until(ctx, 60, fn -> state(ctx) == "ejecting_reward" end)

    key = Valimc.Protocol.ItemTypes.id("trial_key")
    paid? = &match?(%{kind: :item, stack: %{item_id: ^key}}, &1)
    until(ctx, 60, fn -> match?([_], entries(ctx, paid?)) end)
    until(ctx, 60, fn -> state(ctx) == "cooldown" end)
    refute is_map_key(fields(ctx), "registered_players")
    until(ctx, 90, fn -> state(ctx) == "waiting_for_players" end)
    assert Map.keys(fields(ctx)) -- ~w(normal_config spawn_data target_cooldown_length) == []
  end

  test "a vault goes on paying after a crash and a move, and remembers whom", ctx do
    place(ctx, "vault", "ejecting", """
    {config:{key_item:{id:"minecraft:trial_key",count:1}},server_data:{
      rewarded_players:[[I;0,0,0,94]],total_ejections_needed:3,items_to_eject:[
       {id:"minecraft:emerald",count:3},{id:"minecraft:arrow",count:5},{id:"minecraft:diamond",count:1}]}}
    """)

    names = fn ctx ->
      for %{stack: stack} <- entries(ctx, &match?(%{kind: :item}, &1)) do
        "minecraft:" <> name = Valimc.Protocol.ItemTypes.item(stack.item_id)["name"]
        name
      end
      |> Enum.sort()
    end

    left = fn ctx ->
      {:compound, server} = fields(ctx)["server_data"]
      length(NBT.items(server["items_to_eject"] || NBT.list([])))
    end

    until(ctx, 5, fn -> left.(ctx) == 2 end)
    ctx = crash(ctx)
    assert {names.(ctx), left.(ctx), state(ctx)} == {["diamond"], 2, "ejecting"}
    until(ctx, 25, fn -> left.(ctx) == 1 end)
    ctx = move(ctx)
    until(ctx, 25, fn -> left.(ctx) == 0 end)
    until(ctx, 25, fn -> state(ctx) == "inactive" end)
    assert names.(ctx) == ["arrow", "diamond", "emerald"]
    {:compound, server} = fields(ctx)["server_data"]
    assert server["rewarded_players"] == NBT.list([{:int_array, @hero}])
    refute is_map_key(server, "total_ejections_needed")

    # With nobody near it writes nothing.
    before = fields(ctx)
    step(ctx, 50)
    assert fields(ctx) == before
  end

  test "one just placed has its block entity, and is out while it has no mob", ctx do
    {:ok, observed} = Region.observe_blocks(ctx.owner, [ctx.at])
    waiting = Blocks.state("trial_spawner", %{"trial_spawner_state" => "waiting_for_players"})
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, %{ctx.at => waiting})
    assert fields(ctx) == %{}
    until(ctx, 3, fn -> state(ctx) == "inactive" end)
  end

  test "what hangs over a trial is not felt, pushed or hurt, and falls when it is due", ctx do
    {x, y, z} = at = ctx.at
    piston = {x, y, z + 1}
    {:ok, observed} = Region.observe_blocks(ctx.owner, [at, piston, {x, y, z + 2}])
    plate = Blocks.default_state("oak_pressure_plate")
    facing = Blocks.state("piston", %{"facing" => "north", "extended" => "false"})
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, %{at => plate, piston => facing})
    hanging = OminousItemSpawner.new(ItemStack.new("trial_key"), 60)
    {:ok, tnt} = Body.new("minecraft:tnt")
    tnt = put_in(tnt.data.fuse, 20)

    records = [
      Store.body_record(hanging, <<1::128>>, {x + 0.5, y + 0.0, z + 0.5}),
      Store.body_record(tnt, <<2::128>>, {x - 1.5, y + 0.0, z + 0.5})
    ]

    :ok = Region.drop_items(ctx.owner, records)
    kept = &match?(%{entity: %{uuid: <<1::128>>}}, &1)
    step(ctx, 10)
    {:ok, %{blocks: blocks}} = Region.observe_blocks(ctx.owner, [at])
    assert blocks[at] == plate

    # A piston's head comes into where it hangs.
    {:ok, observed} = Region.observe_blocks(ctx.owner, [{x, y, z + 2}])
    power = %{{x, y, z + 2} => Blocks.default_state("redstone_block")}
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, power)
    head = Blocks.block_id(Blocks.default_state("piston_head"))

    until(ctx, 8, fn ->
      {:ok, %{blocks: blocks}} = Region.observe_blocks(ctx.owner, [at])
      Blocks.block_id(blocks[at]) == head
    end)

    until(ctx, 30, fn -> entries(ctx, &match?(%{entity: %{uuid: <<2::128>>}}, &1)) == [] end)
    step(ctx, 2)
    assert [%{entity: entity}] = entries(ctx, kept)
    assert {entity.x, entity.y, entity.z} == {x + 0.5, y + 0.0, z + 0.5}
    until(ctx, 40, fn -> entries(ctx, kept) == [] end)
    key = Valimc.Protocol.ItemTypes.id("trial_key")
    assert [_] = entries(ctx, &match?(%{kind: :item, stack: %{item_id: ^key}}, &1))
  end
end
