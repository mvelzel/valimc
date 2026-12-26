defmodule Valimc.SpringsRegionTest do
  @moduledoc """
  Conduits and potent sulfur in a region owner (VMC-045d), at a section's
  border: a frame wakes a conduit, which strikes one hostile mob in the water
  until it is gone; a geyser throws up what stands in it, rests and erupts by
  its countdown, which a restart keeps; the gas over still water sickens a mob.
  The rules themselves are the `springs` stage's.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.PotentSulfur
  alias Valimc.Data.{Blocks, EffectTypes, NBT}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.TestBodies
  alias Valimc.TestScope
  alias Valimc.World.Region

  @nausea EffectTypes.id("nausea")

  setup do
    nonce = System.unique_integer([:positive])
    key = {77_000 + rem(nonce, 333) * 3, 3107}
    {rx, rz} = key
    east = {rx + 1, rz}
    base = Path.join(System.tmp_dir!(), "valimc-springs-#{nonce}")

    TestScope.isolate(TestScope.neighborhood(key),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      random_tick_speed: 0,
      mob_goals: false
    )

    File.mkdir_p!(base)
    # The border's x: the section `east` starts there.
    {edge, z} = {(rx + 1) * 128, rz * 128 + 64}

    # A basin of glass, five deep, over the border.
    basin =
      for x <- (edge - 7)..(edge + 7), y <- 60..69, dz <- -7..7, into: %{} do
        wall? = abs(x - edge) == 7 or abs(dz) == 7 or y == 60
        name = if wall?, do: "glass", else: if(y <= 65, do: "water", else: "air")
        {{x, y, z + dz}, b(name)}
      end

    for {section, side} <- [{key, &(&1 < edge)}, {east, &(&1 >= edge)}] do
      Valimc.TestDisk.write(base, section, :items, %{records: []})
      cells = Map.filter(basin, fn {{x, _, _}, _} -> side.(x) end)
      Valimc.TestDisk.write(base, section, :blocks, cells)
    end

    {owner, other} = owners(key, east)

    on_exit(fn ->
      for k <- TestScope.neighborhood(key),
          {pid, _} <- Valimc.TestWorld.registered(k),
          do: TestScope.kill(pid)

      File.rm_rf(base)
    end)

    ctx = %{key: key, east: east, owner: owner, other: other, edge: edge, z: z}
    step(ctx, 1)
    ctx
  end

  # Both sections loaded and in one group, which the regionizer makes of them
  # in its own time: a step of one steps both only then.
  defp owners(key, east) do
    for k <- [key, east], do: {:ok, _} = Valimc.TestWorld.item_owner(k)
    :ok = Valimc.World.Regionizer.settle(:overworld)

    [{pid, _} = owner, {pid, _} = other] =
      for k <- [key, east], do: elem(Valimc.TestWorld.item_owner(k), 1)

    {owner, other}
  end

  defp b(name, properties \\ %{}), do: Blocks.state(name, properties)

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    for key <- [ctx.key, ctx.east], do: TestScope.simulate(pid, key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp get(owner, position) do
    {:ok, %{blocks: %{^position => state}}} = Region.observe_blocks(owner, [position])
    state
  end

  defp section(ctx, key), do: Valimc.TestRegion.section(elem(ctx.owner, 0), key)

  defp entry(ctx, uuid) do
    Enum.find_value([ctx.key, ctx.east], fn key ->
      Enum.find_value(section(ctx, key).entities.store.entries, fn {_, entry} ->
        if entry.entity.uuid == uuid, do: entry
      end)
    end)
  end

  defp living(ctx, uuid), do: Store.record(entry(ctx, uuid)).mob.living
  defp health(ctx, uuid), do: living(ctx, uuid).health.value

  defp tag(ctx, key, position) do
    {:ok, {:compound, fields}} = NBT.read(section(ctx, key).block_entities.entries[position].nbt)
    fields
  end

  defp put(owner, type, at) do
    {:ok, body} = Body.new("minecraft:" <> type)
    uuid = :crypto.strong_rand_bytes(16)
    :ok = Region.drop_items(owner, [Store.body_record(body, uuid, at)])
    uuid
  end

  # The ticks until the potent sulfur at `at` is `kind`, at most a minute.
  defp until(ctx, owner, at, kind) do
    Enum.find(1..1200, fn _ ->
      step(ctx, 1)
      PotentSulfur.kind(get(owner, at)) == kind
    end)
  end

  # Potent sulfur on `below`, at the basin's floor under four blocks of water.
  defp sulfur(ctx, dx, below) do
    at = {ctx.edge + dx, 61, ctx.z}
    {x, y, z} = at
    owner = if dx < 0, do: ctx.owner, else: ctx.other
    set(owner, %{at => b("potent_sulfur")})
    # It takes its state from the block that changes under it.
    set(owner, %{{x, y - 1, z} => b(below)})
    step(ctx, 1)
    {owner, at}
  end

  defp frame({x, y, z}, sides) do
    for dx <- -2..2,
        dy <- -2..2,
        dz <- -2..2,
        max(abs(dx), max(abs(dy), abs(dz))) == 2,
        {side, true} <- [x: dx == 0, y: dy == 0, z: dz == 0],
        side in sides,
        into: %{},
        do: {{x + dx, y + dy, z + dz}, b("prismarine")}
  end

  test "a conduit over the border wakes with its frame and hunts with all of it", ctx do
    at = {ctx.edge, 63, ctx.z}
    set(ctx.other, %{at => b("conduit", %{"waterlogged" => "true"})})
    step(ctx, 41)
    assert section(ctx, ctx.east).springs.conduits[at].size == 0

    {west, east} = Map.split_with(frame(at, [:x, :y, :z]), fn {{x, _, _}, _} -> x < ctx.edge end)
    # Without its western side it works and does not hunt.
    set(ctx.other, east)
    zombie = put(ctx.owner, "drowned", {ctx.edge - 3.5, 62.0, ctx.z + 4.5})
    cow = put(ctx.owner, "cow", {ctx.edge - 4.5, 62.0, ctx.z - 4.5})
    step(ctx, 41)
    size = section(ctx, ctx.east).springs.conduits[at].size
    assert size in 16..41
    before = health(ctx, zombie)
    assert tag(ctx, ctx.east, at) == %{}

    set(ctx.owner, west)
    step(ctx, 40)
    assert section(ctx, ctx.east).springs.conduits[at].size == 42
    assert health(ctx, zombie) <= before - 4.0
    assert tag(ctx, ctx.east, at) == %{"Target" => {:int_array, zombie}}
    assert health(ctx, cow) == 10.0

    # Four hearts a look, until it is dead and the conduit has no target.
    step(ctx, 240)
    assert entry(ctx, zombie) == nil
    assert tag(ctx, ctx.east, at) == %{}

    # Its frame broken, it rests.
    set(ctx.other, Map.new(Map.keys(east), &{&1, b("water")}))
    step(ctx, 40)
    refute Valimc.Blocks.Conduit.active?(section(ctx, ctx.east).springs.conduits[at].size)
  end

  test "the Ender Dragon in water is a conduit's target, and is not hurt", ctx do
    at = {ctx.edge, 63, ctx.z}
    {west, east} = Map.split_with(frame(at, [:x, :y, :z]), fn {{x, _, _}, _} -> x < ctx.edge end)
    set(ctx.owner, west)
    set(ctx.other, Map.put(east, at, b("conduit", %{"waterlogged" => "true"})))
    step(ctx, 41)
    assert section(ctx, ctx.east).springs.conduits[at].size == 42

    # Beside the basin: only the edge of its box is in the water, so that it
    # breaks nothing of the frame.
    place = {ctx.edge + 13.0, 62.0, ctx.z + 0.5}
    {:ok, body} = Body.new("minecraft:ender_dragon")
    {phases, _} = TestBodies.dragon_phases(10, place, 0.0)
    brain = TestBodies.dragon_actor(phases)
    dragon = :crypto.strong_rand_bytes(16)
    body = %{body | data: %{body.data | phase: 10, brain: brain}}
    :ok = Region.drop_items(ctx.other, [Store.body_record(body, dragon, place)])

    assert Enum.any?(1..41, fn _ ->
             step(ctx, 1)
             tag(ctx, ctx.east, at) == %{"Target" => {:int_array, dragon}}
           end)

    step(ctx, 1)
    assert health(ctx, dragon) == 200.0
  end

  test "a geyser without rest throws up what is in its column, over the border too", ctx do
    {owner, {x, _, z} = at} = sulfur(ctx, 0, "lava")
    assert PotentSulfur.kind(get(owner, at)) == :continuous
    inside = put(ctx.owner, "pig", {x - 0.3, 64.0, z + 0.5})
    outside = put(ctx.owner, "pig", {x - 4.5, 64.0, z + 0.5})
    # Gravel it holds has not fallen the twenty blocks it came down (VMC-060a).
    gravel = Body.falling_block(b("gravel"), {x, 90, z})
    gravel = put_in(gravel.data.fall_distance, 20.0)
    fallen = :crypto.strong_rand_bytes(16)
    record = Store.body_record(gravel, fallen, {x + 0.5, 64.0, z + 0.5})
    :ok = Region.drop_items(ctx.other, [record])
    step(ctx, 12)
    assert entry(ctx, fallen).body.data.fall_distance < 3.0
    assert entry(ctx, inside).entity.y > 67.0
    assert entry(ctx, outside).entity.y < 66.5
  end

  test "a periodic geyser rests and erupts by its countdown, which is saved", ctx do
    {owner, at} = sulfur(ctx, 1, "magma_block")
    assert PotentSulfur.kind(get(owner, at)) == :dormant
    assert tag(ctx, ctx.east, at) == %{"countdown" => {:int, -1}}
    seed = Valimc.World.Spec.current().seed
    # Four blocks of water: 45 to 60 seconds.
    left = PotentSulfur.countdown(:dormant, -1, at, 4, seed)
    assert left in 44..59
    step(ctx, 20)
    assert %{countdown: ^left} = section(ctx, ctx.east).springs.sulfur[at]
    step(ctx, 100)
    kept = left - 5
    :ok = Region.flush(elem(ctx.owner, 0))
    assert tag(ctx, ctx.east, at) == %{"countdown" => {:int, kept}}

    # A restart goes on from there.
    TestScope.kill(elem(ctx.owner, 0))
    {west, owner} = owners(ctx.key, ctx.east)
    ctx = %{ctx | owner: west, other: owner}
    assert until(ctx, owner, at, :erupting) in (20 * (kept - 1) + 1)..(20 * kept)
    seconds = PotentSulfur.countdown(:erupting, 0, at, 4, seed) + 1
    assert seconds in 4..5
    assert until(ctx, owner, at, :dormant) == 20 * seconds

    # Its water gone, it is dry and does nothing.
    {x, y, z} = at
    set(owner, %{{x, y + 1, z} => b("stone")})
    assert PotentSulfur.kind(get(owner, at)) == :dry
    step(ctx, 1)
    assert %{gas: [], turns: [], jets: []} = section(ctx, ctx.east).springs
  end

  test "the gas over still water sickens a mob whose eyes are just over it", ctx do
    {owner, {x, _, z} = at} = sulfur(ctx, 0, "stone")
    assert PotentSulfur.kind(get(owner, at)) == :wet
    # Its eyes a little over the water, up to 66, and one deep down.
    near = put(ctx.owner, "zombie", {x - 0.8, 64.6, z + 0.5})
    far = put(ctx.owner, "zombie", {x - 5.5, 62.0, z + 0.5})
    step(ctx, 11)
    assert Map.has_key?(living(ctx, near).effects, @nausea)
    refute Map.has_key?(living(ctx, far).effects, @nausea)
  end
end
