defmodule Valimc.MobBorderTest do
  @moduledoc """
  Mobs know no section borders (VMC-097c): a scene laid over the border of two
  sections of a group goes tick by tick as the same scene inside one of them.
  """
  # Entity ids give a mob the ticks it thinks on: no other test takes any.
  use ExUnit.Case, async: false
  alias Valimc.Entity.{Body, Ids, Store}
  alias Valimc.TestScope
  alias Valimc.World.{Clock, Region}

  # What keeps a frog from leaping and a warden from digging away.
  @memories %{
    "frog" => %{long_jump_cooling_down: {9_999, :never}},
    "warden" => %{dig_cooldown: {true, 9_999}}
  }

  setup do
    :ok = Clock.configure({:advance_weather, false})
    :ok = Clock.configure({:weather, :clear, 0})
    # A villager a zombie kills rises.
    {difficulty, _} = Clock.difficulty()
    :ok = Clock.configure({:difficulty, 3, true})
    # Night: no zombie burns.
    :ok = Clock.configure({"minecraft:overworld", :ticks, 18_000})

    on_exit(fn ->
      Clock.configure({:difficulty, difficulty.level, true})
      Clock.configure({:advance_weather, true})
    end)
  end

  # Two sections of one group, floored around the scene's middle: their
  # border, or `inside` blocks east of it.
  defp group(inside) do
    nonce = System.unique_integer([:positive])
    west = {90_000 + rem(nonce, 3_333) * 3, 2300}
    east = {elem(west, 0) + 1, 2300}
    base = Path.join(System.tmp_dir!(), "valimc-border-#{nonce}")

    TestScope.isolate([west, east],
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false,
      item_simulation: true
    )

    on_exit(fn ->
      for key <- [west, east],
          {pid, _} <- Valimc.TestWorld.registered(key),
          do: TestScope.kill(pid)

      File.rm_rf(base)
    end)

    for key <- [west, east], do: Valimc.TestDisk.write(base, key, :items, %{records: []})
    {:ok, {pid, we}} = Valimc.TestWorld.item_owner(west)
    {:ok, {other, ee}} = Valimc.TestWorld.item_owner(east)
    {:ok, [_]} = Region.hand_over(other, pid)

    Valimc.TestWait.until(fn ->
      match?({^pid, _, _}, Valimc.TestWorld.lookup(east))
    end)

    {x, z} = {elem(east, 0) * 128 + inside, 2300 * 128 + 64}
    stone = Valimc.Data.Blocks.default_state("stone")
    floor = for dx <- -12..11, dz <- -8..7, do: {x + dx, 63, z + dz}

    for {epoch, cells} <-
          Enum.group_by(floor, &if(elem(&1, 0) < elem(east, 0) * 128, do: we, else: ee)) do
      {:ok, observed} = Region.observe_blocks({pid, epoch}, [hd(cells)])
      {:ok, _} = Region.set_blocks({pid, epoch}, observed.fence, Map.new(cells, &{&1, stone}))
    end

    TestScope.simulate({pid, we}, west)
    TestScope.simulate({pid, ee}, east)
    %{pid: pid, west: we, east: ee, border: elem(east, 0) * 128, x: x, z: z}
  end

  # Client run 3 of M6: a furnace gives its experience to the player beside it.
  test "what a section awards on the other side of the border comes to be there" do
    group = group(0)
    orbs = Valimc.Entity.ExperienceOrbs.drop({group.x + 1.5, 64.0, group.z + 0.5}, 5)
    assert :ok = Region.drop_items({group.pid, group.west}, orbs)

    held = fn epoch -> Enum.map(Map.values(store(group, epoch).entries), & &1.entity.uuid) end

    assert held.(group.west) == []
    assert Enum.sort(held.(group.east)) == Enum.sort(Enum.map(orbs, & &1.uuid))
  end

  # The mobs `[{type, dx, dz, change}]` around the scene's middle.
  defp cast(group, mobs) do
    align(group)

    for {{type, dx, dz, change}, i} <- Enum.with_index(mobs, 1) do
      {:ok, body} = Body.new("minecraft:" <> type)
      # Each its own random, the same in both scenes.
      mind = %{random: i * 7_919, memories: Map.get(@memories, type, %{})}
      body = change.(if(body.mob, do: put_in(body.mob.ai, mind), else: body))
      record = Store.body_record(body, <<i::128>>, {group.x + dx, 64.0, group.z + dz})
      epoch = if group.x + dx < group.border, do: group.west, else: group.east
      :ok = Region.drop_items({group.pid, epoch}, [record])
    end
  end

  # A mob thinks on every other tick by its id: the next id is even with the
  # clock.
  defp align(group) do
    tick = Valimc.TestRegion.section({group.pid, group.west}).game_tick
    {:ok, id} = Ids.next()
    if rem(id + tick, 2) == 0, do: align(group)
  end

  # Each section draws from a random of its own: every tick the same in both.
  defp shuffle(group, tick) do
    random = Valimc.Data.JavaRandom.new(tick)

    :sys.replace_state(group.pid, fn state ->
      sections = state.sections
      reseed = &put_in(&1.resource.ai_random, random)
      %{state | sections: Map.new(sections, fn {key, s} -> {key, reseed.(s)} end)}
    end)
  end

  # What stands in the group: each mob by its uuid (a newborn's is its
  # type), about the middle.
  defp look(group) do
    for epoch <- [group.west, group.east],
        store = store(group, epoch),
        {_, %{kind: :mob} = entry} <- store.entries,
        into: %{} do
      %{entity: e} = entry
      body = Valimc.TestBodies.body(entry)
      uuid = if e.uuid <= <<9::128>>, do: :binary.last(e.uuid), else: body.type

      health =
        if body.mob,
          do: Map.take(body.mob.living.health, [:value, :hurt_ticks, :death_ticks]),
          else: body.data

      at = {e.x - group.x, e.y, e.z - group.z}
      {uuid, %{type: body.type, at: at, motion: body.velocity, yaw: body.yaw, health: health}}
    end
  end

  defp store(group, epoch), do: Valimc.TestRegion.section({group.pid, epoch}).entities.store

  # The scene's ticks over the border and inside a section, until `done`.
  defp same(mobs, ticks, done) do
    [over, inside] =
      for middle <- [0, 64] do
        group = group(middle)
        cast(group, mobs)

        for tick <- 1..ticks do
          shuffle(group, tick)
          Region.step({group.pid, group.west}, 1)
          look(group)
        end
      end

    last = Enum.find_index(inside, done)
    assert last, "the scene never came to it: #{inspect(List.last(inside))}"

    for {{a, b}, tick} <- Enum.with_index(Enum.zip(over, inside)),
        tick <= last,
        do: assert({tick, a} == {tick, b})
  end

  defp plain(body), do: body
  defp still(body), do: put_in(body.mob.no_ai, true)
  defp frail(body), do: put_in(body.mob.living.health.value, 1.0)

  defp hurt?(%{health: health}, most), do: health.value < most

  test "an iron golem sees and hits a zombie" do
    mobs = [{"zombie", -4.5, 0.5, &plain/1}, {"iron_golem", 4.5, 0.5, &plain/1}]
    same(mobs, 200, &hurt?(&1[1], 20))
  end

  test "a zombie makes a villager one of its own" do
    mobs = [{"zombie", -3.5, 0.5, &plain/1}, {"villager", 1.5, 0.5, &still(frail(&1))}]
    same(mobs, 400, &is_map_key(&1, "minecraft:zombie_villager"))
  end

  test "a frog eats a small slime" do
    mobs = [
      {"frog", -2.5, 0.5, &plain/1},
      {"slime", 1.5, 0.5, &still(frail(put_in(&1.data.size, 1)))}
    ]

    same(mobs, 400, &(not is_map_key(&1, 2)))
  end

  test "cows in love have a calf" do
    love = &put_in(&1.data.in_love, 600)
    mobs = [{"cow", -3.5, 0.5, love}, {"cow", 3.5, 0.5, love}]
    same(mobs, 200, &is_map_key(&1, "minecraft:cow"))
  end

  test "a warden pinched by animals beyond the border kills one" do
    mobs = [
      {"warden", -0.05, 0.5, &plain/1},
      {"goat", 0.0, -0.25, &still/1},
      {"cow", 0.0, 1.25, &still/1}
    ]

    same(mobs, 400, &(map_size(&1) < 3))
  end

  test "a wither's heads look for cows" do
    mobs = [{"wither", -5.5, 0.5, &plain/1}, {"cow", 7.5, 0.5, &still/1}]
    same(mobs, 300, &(not is_map_key(&1, 2) or hurt?(&1[2], 10)))
  end

  test "a zombie's spear breaks a boat on its way" do
    spear = %{mainhand: Valimc.Protocol.ItemStack.new("minecraft:iron_spear")}

    mobs = [
      {"zombie", -5.5, 0.5, &put_in(&1.mob.equipment, spear)},
      {"oak_boat", 1.5, 0.5, &plain/1},
      {"villager", 4.5, 0.5, &still/1}
    ]

    same(mobs, 300, &(not is_map_key(&1, 2)))
  end

  test "a villager gossips about who murdered another it saw" do
    source = Valimc.Living.DamageSource.new(:player_attack)
    player = %{uuid: <<8::128>>, entity_id: 1, player: true, type: "minecraft:player"}
    hit = %{source: source, amount: 100.0, attacker: Map.put(player, :mainhand, nil)}

    for middle <- [0, 64] do
      group = group(middle)
      cast(group, [{"villager", -2.5, 0.5, &plain/1}, {"villager", 2.5, 0.5, &plain/1}])
      Region.step({group.pid, group.west}, 40)
      epoch = if middle == 0, do: group.west, else: group.east
      {:ok, _} = Region.hurt_entity({group.pid, epoch}, <<1::128>>, hit)
      Region.step({group.pid, group.west}, 1)
      store = store(group, group.east)
      {:ok, {_, id, _}} = Store.find(store, <<2::128>>)
      {targets, _} = Valimc.TestBodies.body(store.entries[id]).data.gossips
      assert inspect(targets) =~ "major_negative", "middle #{middle}: #{inspect(targets)}"
    end
  end
end
