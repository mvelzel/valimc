defmodule Valimc.HorseConnectionTest do
  @moduledoc """
  A player and the horse family through a connection (VMC-046c1): sugar
  betters a wild horse's temper, golden carrots bring two tame ones to a foal
  between its parents, a llama spits at who hurt it, and lightning's skeleton
  trap springs on who comes near (VMC-046c4). How they behave is the vanilla
  stages' (`animals`, `projectiles`).
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Data.NBT
  alias Valimc.Entity.{Body, EntityTag, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestPlayer, TestWait}
  alias Valimc.World.Region

  setup do
    ctx = TestPlayer.scope("Horses", {156_000, 997}, survival: {2, false})
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    ctx
  end

  # The live mobs of `type`: `{id, record}`.
  defp mobs(owner, type) do
    for {id, %{kind: :mob, native: ref, body: %{type: ^type}}} <-
          Valimc.TestRegion.section(owner).entities.store.entries,
        [record] = Valimc.Native.mob_section_records(ref, [id]),
        do: {id, record}
  end

  defp put(owner, type, uuid, position, data) do
    {:ok, body} = Body.new(type)
    {patch, left} = EntityTag.read(type, data)
    true = left == %{}

    :ok =
      Region.drop_items(owner, [Store.body_record(EntityTag.apply(body, patch), uuid, position)])

    TestWait.until(fn ->
      Enum.find_value(mobs(owner, type), fn {id, r} -> r.uuid == uuid && id end)
    end)
  end

  defp attributes(health, speed, jump) do
    NBT.list(
      for {id, value} <- [max_health: health, movement_speed: speed, jump_strength: jump],
          do: {:compound, %{"id" => {:string, "minecraft:#{id}"}, "base" => NBT.double(value)}}
    )
  end

  defp interact(client, id),
    do: Client.send_packet(client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])

  defp hold(client, pid, slot) do
    Client.send_packet(client, :play, "set_carried_item", <<slot::16>>)
    TestWait.until(fn -> TestPlayer.state(pid).inventory.selected == slot end)
  end

  test "a skeleton trap waits for a player, then rides at it", ctx do
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {x, z} = {floor(ctx.pose.x) + 5, floor(ctx.pose.z)}
    Valimc.World.Lightning.fall(:overworld, {x, 64, z}, {true, nil})
    [horses, riders] = ["minecraft:skeleton_horse", "minecraft:skeleton"]

    [{_, %{uuid: trap, data: %{trap: true, tame: false}}}] =
      TestWait.until(fn -> match?([_], mobs(owner, horses)) && mobs(owner, horses) end)

    assert mobs(owner, riders) == []
    TestPlayer.save(ctx, ctx.pose, Inventory.new())
    {_client, pid} = TestPlayer.login(ctx)

    TestWait.until(fn ->
      length(mobs(owner, riders)) == 4 and length(mobs(owner, horses)) == 4
    end)

    called = for {_, horse} <- mobs(owner, horses), do: horse
    assert Enum.all?(called, &(&1.data.tame and not &1.data.trap and &1.data.age == 0))
    assert Enum.count(called, & &1.mob[:persistent]) == 3
    skeletons = for {_, skeleton} <- mobs(owner, riders), do: skeleton

    assert Enum.sort(for s <- skeletons, do: s.mob[:vehicle]) ==
             Enum.sort(for h <- called, do: h.uuid)

    assert trap in Enum.map(called, & &1.uuid)
    assert Enum.all?(skeletons, &(&1.mob[:persistent] and is_map(&1.mob.equipment[:head])))
    assert Enum.all?(skeletons, &is_map(&1.mob.equipment[:mainhand]))

    # What it called is safe at first. Its bolts only showed.
    [%{uuid: skeleton, mob: %{living: living}} | _] = skeletons
    assert living.shield in 1..60
    source = Valimc.Living.DamageSource.new(:generic)
    hit = %{source: source, amount: 5.0, attacker: nil}
    Region.hurt_entity(owner, skeleton, hit)
    {_, %{mob: after_hit}} = Enum.find(mobs(owner, riders), fn {_, r} -> r.uuid == skeleton end)
    assert after_hit.living.health.value == living.health.value
    assert TestPlayer.state(pid).player.living.health.value > 0

    TestWait.until(fn ->
      Enum.all?(mobs(owner, riders), fn {_, r} -> not is_map_key(r.mob.living, :shield) end)
    end)
  end

  test "sugar calms, golden carrots breed, and a llama spits back", ctx do
    %{x: x, z: z} = ctx.pose

    player = %{
      living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
      x: x,
      y: 64.0,
      z: z,
      yaw: -90.0,
      pitch: 0.0,
      game_mode: GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      last_death: nil,
      food: %Valimc.Player.Food{}
    }

    TestPlayer.save(ctx, player, %Inventory{
      slots: %{36 => ItemStack.new("sugar", 8), 37 => ItemStack.new("golden_carrot", 8)}
    })

    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    still = %{"NoAI" => {:byte, 1}}

    # A wild donkey: sugar makes it three less wild, up to a hundred.
    donkey = put(owner, "minecraft:donkey", <<1::128>>, {x + 2.0, 64.0, z}, still)
    interact(client, donkey)

    TestWait.until(fn ->
      match?([{_, %{data: %{temper: 3, tame: false}}}], mobs(owner, "minecraft:donkey"))
    end)

    TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[36].count == 7 end)

    # Two tame horses the player feeds have a foal, whose attributes lie
    # within the family's bounds and whose owner nobody is.
    hold(client, pid, 1)

    parents =
      for {n, health, coat} <- [{2, 20.0, 1}, {3, 30.0, 1}] do
        put(owner, "minecraft:horse", <<n::128>>, {x + 1.0, 64.0, z + n - 1.5}, %{
          "Tame" => {:byte, 1},
          "Health" => NBT.float(health),
          "Variant" => {:int, coat},
          "attributes" => attributes(health, 0.2, 0.7)
        })
      end

    for id <- parents do
      interact(client, id)

      TestWait.until(fn ->
        Enum.any?(mobs(owner, "minecraft:horse"), fn {i, r} -> i == id and r.data.in_love > 0 end)
      end)
    end

    foal =
      TestWait.until(fn ->
        Enum.find_value(mobs(owner, "minecraft:horse"), fn {_, r} -> r.data.age < 0 && r end)
      end)

    assert %{tame: false, owner: nil, variant: _} = foal.data
    base = &foal.mob.attributes["minecraft:#{&1}"].base
    assert base.("max_health") >= 15.0 and base.("max_health") <= 30.0
    assert base.("movement_speed") >= 0.1125 and base.("movement_speed") <= 0.3375
    assert base.("jump_strength") >= 0.4 and base.("jump_strength") <= 1.0
    assert TestPlayer.state(pid).inventory.slots[37].count == 6

    # A llama spits once at who hits it, one point of damage, but not always
    # well. Then it may walk out of reach, so another one takes its turn. As in
    # vanilla, one hit before its first tick does not know of it.
    TestWait.until(fn -> TestPlayer.state(pid).player.living.health.value == 20.0 end)

    assert Enum.any?(5..14, fn n ->
             at = {x - 2.0, 64.0, z - 1.0}
             llama = put(owner, "minecraft:llama", <<n::128>>, at, %{})
             born = Valimc.TestRegion.section(owner).game_tick
             TestWait.until(fn -> Valimc.TestRegion.section(owner).game_tick > born + 2 end)
             Client.send_packet(client, :play, "attack", Wire.varint(llama))

             Enum.any?(1..80, fn _ ->
               Process.sleep(50) && TestPlayer.state(pid).player.living.health.value == 19.0
             end)
           end)
  end
end
