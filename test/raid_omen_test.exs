defmodule Valimc.RaidOmenTest do
  @moduledoc """
  Raid Omens across group lines (VMC-044e2): an omen delivered by intent to
  the group of a loaded village and to a section not loaded, applied once
  per player and sequence (`Txn.Receipts`), its duplicate answered from the
  receipt after a crash, a conflicting one refused; and what a player's
  omen ledger keeps.
  """
  use ExUnit.Case, async: false
  # Not async: it changes the world clock's time of day and difficulty.
  alias Valimc.Data.{Blocks, Grid}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Player.Omens
  alias Valimc.TestScope
  alias Valimc.World.{Clock, Raids, Region}

  @source <<44, 5, 2::112>>

  setup do
    nonce = System.unique_integer([:positive])
    key = {74_000 + rem(nonce, 333) * 9, 2911}
    far = {elem(key, 0) + 6, 2911}
    base = Path.join(System.tmp_dir!(), "valimc-omen-#{nonce}")
    day = Clock.snapshot().clocks["minecraft:overworld"].total_ticks
    difficulty = elem(Clock.difficulty(), 0).level
    scopes = TestScope.neighborhood(key) ++ TestScope.neighborhood(far)

    TestScope.isolate(scopes, world_path: base, item_simulation: true, region_ticks: :manual)

    File.mkdir_p!(base)
    stone = Blocks.default_state("stone")

    for k <- [key, far] do
      {rx, rz} = k
      {x0, z0} = {rx * 128 + 64, rz * 128 + 64}

      floor =
        for x <- (x0 - 40)..(x0 + 40),
            z <- (z0 - 40)..(z0 + 40),
            into: %{},
            do: {{x, 63, z}, stone}

      cells =
        if k == key do
          head =
            Blocks.state("red_bed", %{"facing" => "east", "part" => "head", "occupied" => "false"})

          foot =
            Blocks.state("red_bed", %{"facing" => "east", "part" => "foot", "occupied" => "false"})

          floor |> Map.put({x0 + 3, 64, z0}, head) |> Map.put({x0 + 2, 64, z0}, foot)
        else
          floor
        end

      Valimc.TestDisk.write(base, k, :items, %{records: []})
      Valimc.TestDisk.write(base, k, :blocks, cells)
    end

    on_exit(fn ->
      :ok = Clock.configure({"minecraft:overworld", :ticks, day})
      :ok = Clock.configure({:difficulty, difficulty, true})

      for k <- scopes, {pid, _} <- Valimc.TestWorld.registered(k) do
        try do
          :sys.resume(pid)
          TestScope.kill(pid)
        catch
          :exit, _ -> :ok
        end
      end

      File.rm_rf(base)
    end)

    {rx, rz} = key
    {fx, fz} = far

    %{
      key: key,
      far: far,
      at: {rx * 128 + 64, rz * 128 + 64},
      far_at: {fx * 128 + 64, fz * 128 + 64}
    }
  end

  defp village(ctx) do
    :ok = Clock.configure({:difficulty, 2, true})
    :ok = Clock.configure({"minecraft:overworld", :ticks, 13_000})
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    {x0, z0} = ctx.at
    {:ok, body} = Body.new("minecraft:villager")
    record = Store.body_record(body, <<31::128>>, {x0 + 0.5, 64.0, z0 + 0.5})
    :ok = Region.drop_items(owner, [record])
    {pid, _} = owner

    Valimc.TestWait.until(fn ->
      TestScope.simulate(pid, ctx.key)
      Region.step({pid, nil}, 10)
      Valimc.TestRegion.section(owner).poi_claims != %{}
    end)

    owner
  end

  defp intent(sequence, position, amplifier \\ 0),
    do: %{
      sequence: sequence,
      dimension: :overworld,
      position: position,
      amplifier: amplifier,
      spectator: false
    }

  defp raids(owner), do: Map.values(Valimc.TestRegion.section(owner).raids)

  test "an omen from another group raises its raid once per sequence", ctx do
    owner = village(ctx)
    {x0, z0} = ctx.at
    at = {x0 + 1, 64, z0}

    assert {:ok, :applied} = Omens.deliver(@source, intent(1, at))
    assert [raid] = raids(owner)
    # The bed's head is the only occupied village POI: the centre.
    assert raid.center == {x0 + 3, 64, z0} and raid.omen_level == 1

    # The same intent again (its sender restarted before the answer): the
    # receipt answers it, and the level stays.
    assert {:ok, :applied} = Omens.deliver(@source, intent(1, at))
    assert [%{omen_level: 1}] = raids(owner)

    receipts = Valimc.TestRegion.section(owner).omen_receipts
    route = Grid.section(:overworld, Grid.chunk_key(elem(at, 0), elem(at, 2)))
    {:ok, digest} = Raids.omen_digest(Map.put(intent(1, at), :source, @source), route)

    assert Raids.classify_omen(receipts, %{source: @source, sequence: 1}, digest) ==
             {:duplicate, :applied}

    # The sender's next omen raises it again; an old sequence is stale, and
    # the same sequence with another omen a conflict.
    assert {:ok, :applied} = Omens.deliver(@source, intent(2, at, 1))
    assert [%{omen_level: 3}] = raids(owner)
    assert {:error, :stale_raid_omen} = Omens.deliver(@source, intent(1, at))
    assert {:error, :raid_omen_conflict} = Omens.deliver(@source, intent(2, at, 2))
    assert [%{omen_level: 3}] = raids(owner)

    # A spectator's omen (vanilla's `createOrExtendRaid` refuses one) is
    # rejected, and so recorded.
    other = <<44, 5, 3::112>>
    assert {:ok, :rejected} = Omens.deliver(other, %{intent(1, at) | spectator: true})
    assert [%{omen_level: 3}] = raids(owner)
  end

  test "a receipt survives its section's crash, so a replay raises nothing", ctx do
    owner = village(ctx)
    {x0, z0} = ctx.at
    at = {x0, 64, z0 + 1}

    assert {:ok, :applied} = Omens.deliver(@source, intent(1, at, 2))
    assert [%{omen_level: 3, id: id}] = raids(owner)

    # The answer came once the receipt's frame was durable: a crash now
    # keeps it, with the raid.
    TestScope.kill(elem(owner, 0))
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    assert [%{omen_level: 3, id: ^id}] = raids(owner)
    assert Map.has_key?(Valimc.TestRegion.section(owner).omen_receipts, @source)

    assert {:ok, :applied} = Omens.deliver(@source, intent(1, at, 2))
    assert [%{omen_level: 3, id: ^id}] = raids(owner)
  end

  test "an omen for a section not loaded loads it and makes the raid there", ctx do
    {x, z} = ctx.far_at
    at = {x + 5, 64, z - 7}
    assert Valimc.TestWorld.registered(ctx.far) == []
    :ok = Clock.configure({:difficulty, 3, true})

    assert {:ok, :applied} = Omens.deliver(@source, intent(1, at, 4))
    {:ok, owner} = Valimc.TestWorld.existing_owner(ctx.far)
    # No village there: the raid's centre is the position itself.
    assert [%{center: ^at, omen_level: 5, started: false}] = raids(owner)
    section = Valimc.TestRegion.section(owner)
    assert Enum.any?(Map.keys(section.tickets.entries), &match?({_, :raid_omen}, &1))
  end

  test "an omen's intent and position are what a player's file may hold" do
    assert Omens.valid_ledger?(Omens.ledger())
    ledger = %{sequence: 2, outgoing: [intent(2, {1, 64, -3})]}
    assert Omens.valid_ledger?(ledger)
    refute Omens.valid_ledger?(%{ledger | sequence: 1})
    refute Omens.valid_ledger?(%{ledger | outgoing: [%{intent(2, {1, 64, -3}) | dimension: :x}]})
    assert Omens.valid_position?({1, -64, 2})
    refute Omens.valid_position?({1.0, 64, 2})
  end

  test "an answer clears its intent; a failure keeps it for later" do
    first = intent(1, {0, 64, 0})
    second = intent(2, {0, 64, 0})

    state = %{
      player: %{raid_omen: %{sequence: 2, outgoing: [first, second]}},
      simulation_clock: %{tick: 100}
    }

    assert %{player: %{raid_omen: %{outgoing: [^second]}}} =
             Omens.delivered(state, 1, {:ok, :applied})

    kept = Omens.delivered(state, 1, {:error, {:retry, :region_unavailable}})
    assert kept.player.raid_omen.outgoing == [first, second] and kept.raid_omen_retry == 200

    assert %{player: %{raid_omen: %{outgoing: [^second]}}} =
             Omens.delivered(state, 1, {:error, :raid_omen_conflict})

    # An answer for another intent changes nothing but the retry.
    assert Omens.delivered(state, 2, {:ok, :applied}).player.raid_omen.outgoing == [first, second]
  end

  test "Raid Omen acting outside a group callback keeps an intent in the current dimension" do
    # A player carried through a portal: the position it kept in the
    # Overworld, its omen acting in the Nether.
    state = %{
      player: %{
        dimension: :the_nether,
        raid_omen_position: {100, 70, -40},
        raid_omen: Omens.ledger(),
        game_mode: %{current: :survival}
      }
    }

    id = Omens.raid_omen()
    {state, false} = Omens.expired(state, %{id => [{1, 2, false, true, true}]}, %{})
    assert state.player.raid_omen_position == nil

    assert state.player.raid_omen == %{
             sequence: 1,
             outgoing: [
               %{
                 sequence: 1,
                 dimension: :the_nether,
                 position: {100, 70, -40},
                 amplifier: 2,
                 spectator: false
               }
             ]
           }

    # Not yet the last tick, or a spectator: nothing.
    again = put_in(state.player.raid_omen_position, {1, 2, 3})
    assert {^again, false} = Omens.expired(again, %{id => [{2, 0, false, true, true}]}, %{})
    spectator = put_in(again.player.game_mode.current, :spectator)

    assert {^spectator, false} =
             Omens.expired(spectator, %{id => [{1, 0, false, true, true}]}, %{})
  end

  test "an unloaded raid's bar leaves the players it showed" do
    id = <<9::128>>
    player = <<8::128>>

    assert [{^player, {:boss_packet, _}}] =
             Raids.unloaded(%{id => %{bar: %{players: [player]}}})

    assert Raids.unloaded(%{id => %{bar: %{players: []}}}) == []
  end
end
