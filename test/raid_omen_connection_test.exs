defmodule Valimc.RaidOmenConnectionTest do
  @moduledoc """
  A player's omens (VMC-044e2): Bad Omen in a village becomes Raid Omen (Bad
  Omen kept one tick, as vanilla's effect loop stops on the new effect),
  Raid Omen's last tick makes the raid in the player's group, a position in
  another group goes by intent, an intent in a player's file goes after a
  restart without raising the raid twice, and Hero of the Village reaches
  only a player in the raid's dimension.
  """
  use ExUnit.Case, async: false
  # Not async: it drives sockets and changes the world clock.
  @moduletag :tcp
  alias Valimc.Data.{Blocks, EffectTypes}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Player.Omens
  alias Valimc.World.{Clock, Region}
  import Valimc.TestPlayer, only: [state: 1, living: 1]

  @bad_omen EffectTypes.id("bad_omen")
  @raid_omen EffectTypes.id("raid_omen")
  @hero EffectTypes.id("hero_of_the_village")

  setup do
    ctx = Valimc.TestPlayer.scope("Omen", {203_000, 991}, survival: {2, false})
    day = Clock.snapshot().clocks["minecraft:overworld"].total_ticks
    {rx, rz} = ctx.key
    far = {rx + 6, rz}
    # Mobs tick in these sections (tests default to no entity simulation).
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)

    on_exit(fn ->
      :ok = Clock.configure({"minecraft:overworld", :ticks, day})

      for {pid, _} <- Valimc.TestWorld.registered(far),
          do: DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)
    end)

    Map.put(ctx, :far, far)
  end

  defp seed(ctx, extra \\ %{}) do
    player =
      ctx.pose
      |> Map.merge(%{
        living: %Valimc.Living{},
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival),
        motion: %Valimc.Player.Motion{},
        last_death: nil,
        food: %Valimc.Player.Food{}
      })
      |> Map.merge(extra)

    Valimc.TestPlayer.save(ctx, player, %Valimc.Menus.Inventory{})

    for y <- [64, 65],
        do: :ok = Valimc.TestRegion.set_published({floor(ctx.pose.x), y, floor(ctx.pose.z)}, 0)
  end

  defp tick(pid), do: Valimc.TestPlayer.tick(pid, :alive)

  # A bed a villager claims three blocks east of the player: a village.
  defp village(ctx) do
    :ok = Clock.configure({"minecraft:overworld", :ticks, 13_000})
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    head = Blocks.state("red_bed", %{"facing" => "east", "part" => "head", "occupied" => "false"})
    foot = Blocks.state("red_bed", %{"facing" => "east", "part" => "foot", "occupied" => "false"})
    stone = Blocks.default_state("stone")

    for dx <- 1..4, do: :ok = Valimc.TestRegion.set_published({x + dx, 63, z}, stone)

    :ok = Valimc.TestRegion.set_published({x + 2, 64, z}, foot)
    :ok = Valimc.TestRegion.set_published({x + 3, 64, z}, head)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, body} = Body.new("minecraft:villager")
    record = Store.body_record(body, <<77::128>>, {x + 1.5, 64.0, z + 0.5})
    :ok = Region.drop_items(owner, [record])

    Valimc.TestWait.until(fn -> Valimc.TestRegion.section(owner).poi_claims != %{} end, 60_000)
    {owner, {x + 3, 64, z}}
  end

  defp effects(pid), do: living(pid).effects

  defp raids(owner), do: Map.values(Valimc.TestRegion.section(owner).raids)

  test "Bad Omen in a village becomes Raid Omen, and its last tick starts the raid", ctx do
    seed(ctx)
    {_client, pid} = Valimc.TestPlayer.login(ctx)
    {owner, bed} = village(ctx)

    assert {:ok, true} =
             Valimc.TestConn.add_effect(pid, @bad_omen, [{120_000, 1, false, false, true}])

    tick(pid)
    block = {floor(ctx.pose.x), 64, floor(ctx.pose.z)}
    # Raid Omen at Bad Omen's amplifier; Bad Omen kept, unticked.
    assert effects(pid)[@raid_omen] == [{600, 1, false, true, true}]
    assert effects(pid)[@bad_omen] == [{120_000, 1, false, false, true}]
    assert state(pid).player.raid_omen_position == block

    tick(pid)
    refute Map.has_key?(effects(pid), @bad_omen)
    assert effects(pid)[@raid_omen] == [{599, 1, false, true, true}]
    assert raids(owner) == []

    # Its last tick: the raid at the occupied POIs' mean, level 2.
    Valimc.TestPlayer.put_living(pid, fn living ->
      %{living | effects: Map.put(living.effects, @raid_omen, [{2, 1, false, true, true}])}
    end)

    tick(pid)
    assert raids(owner) == []
    tick(pid)
    refute Map.has_key?(effects(pid), @raid_omen)
    assert state(pid).player.raid_omen_position == nil
    assert [%{center: ^bed, omen_level: 2, started: false}] = raids(owner)
    assert state(pid).player.raid_omen.outgoing == []
  end

  test "outside a village Bad Omen stays", ctx do
    seed(ctx)
    {_client, pid} = Valimc.TestPlayer.login(ctx)

    assert {:ok, true} =
             Valimc.TestConn.add_effect(pid, @bad_omen, [{100, 0, false, false, true}])

    tick(pid)
    assert effects(pid)[@bad_omen] == [{99, 0, false, false, true}]
    refute Map.has_key?(effects(pid), @raid_omen)
    assert state(pid).player.raid_omen_position == nil
  end

  test "a Raid Omen position in another group goes by intent and clears on its receipt", ctx do
    {fx, fz} = ctx.far
    at = {fx * 128 + 20, 70, fz * 128 + 9}
    seed(ctx, %{raid_omen_position: at})
    {_client, pid} = Valimc.TestPlayer.login(ctx)

    Valimc.TestPlayer.put_living(pid, fn living ->
      %{living | effects: %{@raid_omen => [{1, 3, false, true, true}]}}
    end)

    tick(pid)
    player = state(pid).player
    assert player.raid_omen_position == nil

    assert %{sequence: 1, outgoing: [%{sequence: 1, position: ^at, amplifier: 3}]} =
             player.raid_omen

    Valimc.TestWait.until(fn ->
      tick(pid)
      state(pid).player.raid_omen.outgoing == []
    end)

    # Its receipt is there. (The raid, outside any village, stops at its
    # first tick there, as vanilla's does.)
    {:ok, owner} = Valimc.TestWorld.existing_owner(ctx.far)
    assert %{sequence: 1} = Valimc.TestRegion.section(owner).omen_receipts[ctx.uuid]
  end

  test "an intent in a player's file goes after a restart, its duplicate raising nothing", ctx do
    {fx, fz} = ctx.far
    at = {fx * 128 + 30, 70, fz * 128 + 30}

    intent = %{sequence: 4, dimension: :overworld, position: at, amplifier: 0, spectator: false}

    # The target applied it, then the player's group crashed before the
    # answer: the file still holds the intent. (The raid level it raised
    # once is `RaidOmenTest`'s.)
    assert {:ok, :applied} = Omens.deliver(ctx.uuid, intent)
    seed(ctx, %{raid_omen: %{sequence: 4, outgoing: [intent]}})
    {_client, pid} = Valimc.TestPlayer.login(ctx)

    Valimc.TestWait.until(fn ->
      tick(pid)
      state(pid).player.raid_omen.outgoing == []
    end)

    {:ok, owner} = Valimc.TestWorld.existing_owner(ctx.far)
    assert %{sequence: 4} = Valimc.TestRegion.section(owner).omen_receipts[ctx.uuid]
    assert state(pid).player.raid_omen.sequence == 4
  end

  test "Hero of the Village reaches a player in the raid's dimension only", ctx do
    seed(ctx)
    {_client, pid} = Valimc.TestPlayer.login(ctx)

    hero = fn dimension ->
      Valimc.TestConn.call(pid, fn state ->
        {:noreply, next} = Valimc.Session.Messages.info({:raid_hero, dimension, 2}, state)
        {:reply, :ok, next}
      end)
    end

    :ok = hero.(:the_nether)
    refute Map.has_key?(effects(pid), @hero)
    :ok = hero.(:overworld)
    assert effects(pid)[@hero] == [{48_000, 2, false, false, true}]
  end
end
