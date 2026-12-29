defmodule Valimc.FallingBlockTest do
  @moduledoc """
  Falling blocks (VMC-050a2): sand placed in the air falls and lands on the
  floor, sand falling onto a torch drops as an item, concrete powder falling
  into water hardens, and sand on the world's floor stays.
  """
  use ExUnit.Case, async: true
  alias Valimc.Commands.Source
  alias Valimc.Entity.Body

  @key {-4110, 11}
  @x -526_020
  @z 1450
  @y 90

  setup do
    Valimc.TestScope.isolate([@key], item_simulation: true)
    {:ok, owner} = Valimc.TestWorld.owner(@key)
    :ok = Valimc.TestScope.simulate(owner, @key)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(@key), do: Valimc.TestScope.kill(pid)
    end)

    %{owner: owner}
  end

  defp run(input) do
    source = %{Source.rcon() | dimension: :overworld, position: {@x + 0.5, @y * 1.0, @z + 0.5}}
    Valimc.Commands.run(source, input)
    Source.collect(source)
  end

  defp block(name), do: Valimc.Data.Blocks.default_state(name)
  defp at(x, y, z), do: Valimc.TestBlocks.get({x, y, z})

  defp entries(owner),
    do:
      Valimc.TestRegion.section(owner).entities.store.entries
      |> Map.values()
      |> Enum.map(&Valimc.TestBodies.entry/1)

  test "sand falls and lands, onto a torch it drops, powder hardens in water", %{owner: owner} do
    assert run("fill #{@x - 4} #{@y - 1} #{@z - 4} #{@x + 4} #{@y - 1} #{@z + 4} stone") =~
             "Successfully filled"

    # Onto the floor.
    assert run("setblock #{@x} #{@y + 5} #{@z} sand") =~ "Changed the block"
    # Onto a torch: it lands in the torch's cell, which it cannot replace.
    assert run("setblock #{@x + 2} #{@y} #{@z} torch") =~ "Changed the block"
    assert run("setblock #{@x + 2} #{@y + 4} #{@z} sand") =~ "Changed the block"
    # Into water.
    assert run("setblock #{@x - 2} #{@y} #{@z} water") =~ "Changed the block"
    assert run("setblock #{@x - 2} #{@y + 4} #{@z} red_concrete_powder") =~ "Changed the block"

    Valimc.TestWait.until(fn ->
      at(@x, @y, @z) == block("sand") and at(@x - 2, @y, @z) == block("red_concrete") and
        Enum.any?(entries(owner), &match?(%{kind: :item}, &1))
    end)

    assert at(@x, @y + 5, @z) == block("air")
    assert at(@x + 2, @y, @z) == block("torch")
    assert at(@x + 2, @y + 4, @z) == block("air")
    [item] = Enum.filter(entries(owner), &match?(%{kind: :item}, &1))
    assert item.stack.item_id == Valimc.Protocol.Data.item("sand") and item.stack.count == 1
    refute Enum.any?(entries(owner), &match?(%{body: %Body{type: "minecraft:falling_block"}}, &1))
  end

  # What lies loose meets the blocks it is in (VMC-097k).
  test "loose things meet blocks: a bubble column, ore, deep water", %{owner: owner} do
    # Walls around two shafts of three deep water, the left one over soul sand.
    assert run("fill #{@x - 5} #{@y - 1} #{@z - 1} #{@x + 5} #{@y + 2} #{@z + 1} stone") =~
             "Successfully filled"

    assert run("fill #{@x - 3} #{@y} #{@z} #{@x - 3} #{@y + 2} #{@z} water") =~ "filled"
    assert run("fill #{@x} #{@y} #{@z} #{@x} #{@y + 2} #{@z} water") =~ "filled"
    assert run("setblock #{@x - 3} #{@y - 1} #{@z} soul_sand") =~ "Changed the block"

    Valimc.TestWait.until(fn ->
      Valimc.Data.Blocks.class(at(@x - 3, @y + 2, @z)) == "BubbleColumnBlock"
    end)

    stack = ~s({Item:{id:"minecraft:iron_ingot",count:1}})
    assert run("summon item #{@x - 2.5} #{@y + 0.2} #{@z + 0.5} #{stack}") =~ "Summoned"

    # Falls faster than a block a tick: it hardens at the surface.
    assert run("setblock #{@x} #{@y + 32} #{@z} red_concrete_powder") =~ "Changed the block"

    assert run("setblock #{@x + 3} #{@y + 2} #{@z} redstone_ore") =~ "Changed the block"
    assert run("summon tnt #{@x + 3.5} #{@y + 3.5} #{@z + 0.5} {fuse:400}") =~ "Summoned"

    Valimc.TestWait.until(fn ->
      item = Enum.find(entries(owner), &match?(%{kind: :item}, &1))

      item.entity.y > @y + 2.5 and at(@x, @y + 2, @z) == block("red_concrete") and
        at(@x + 3, @y + 2, @z) == Valimc.Data.Blocks.state("redstone_ore", %{"lit" => "true"})
    end)

    assert run("kill @e[type=tnt]") =~ "Killed"
  end

  # A husk: a zombie's armour, and the sun does not burn it (VMC-043b).
  test "an anvil that falls six blocks onto a husk deals it 10 before armor", %{owner: owner} do
    assert run("fill #{@x - 4} #{@y - 1} #{@z - 4} #{@x + 4} #{@y - 1} #{@z + 4} stone") =~
             "Successfully filled"

    assert run("summon husk #{@x + 0.5} #{@y} #{@z + 0.5} {NoAI:1b}") =~ "Summoned new Husk"
    assert run("setblock #{@x} #{@y + 6} #{@z} anvil") =~ "Changed the block"

    zombie = fn ->
      Enum.find(entries(owner), &match?(%{body: %Body{type: "minecraft:husk"}}, &1))
    end

    Valimc.TestWait.until(fn -> zombie.().body.mob.living.health.value < 20.0 end)
    # Two per block fallen past the first: six blocks, 10, through the
    # husk's natural armor of 2 (anvils do not bypass armor, VMC-037n); a
    # Halloween pumpkin from its spawn takes a quarter off first (VMC-043b).
    worn = zombie.().body.mob.equipment[:head] != nil
    {:ok, dealt} = Valimc.Living.Damage.armor_absorb(if(worn, do: 7.5, else: 10.0), 2.0, 0.0)
    assert zombie.().body.mob.living.health.value == Valimc.Data.Float32.round(20.0 - dealt)
    assert Valimc.Data.Blocks.class(at(@x, @y, @z)) == "AnvilBlock"
  end

  test "a silent one lands and breaks unheard" do
    assert run("fill #{@x} #{@y - 1} #{@z} #{@x + 1} #{@y - 1} #{@z + 1} stone") =~
             "Successfully filled"

    ended = fn name, kept ->
      body = Body.falling_block(block(name), {@x, @y, @z})
      data = %{body.data | drops: false, cancel_drop: true}
      body = %{body | preserved: kept, velocity: {0.0, -0.5, 0.0}, data: data}
      at = %{x: @x + 0.5, y: @y * 1.0, z: @z + 0.5}
      entry = %{entity: at, body: body, revision: 1}

      [{:discard, 1, 1, _, events}] =
        discards(Valimc.World.BlockBodies.tick([{1, entry}], nil, fn _ -> 0 end))

      events
    end

    sand = block("suspicious_sand")
    assert ended.("suspicious_sand", nil) == [{2001, sand}]
    assert ended.("suspicious_sand", "{Silent:1b}") == [{2014, sand}]
    assert ended.("anvil", nil) == [1029]
    assert ended.("anvil", "{Silent:1b}") == []
    # `getStalactiteLandingSound`.
    assert ended.("pointed_dripstone", nil) == [1045]
    assert ended.("icicle", nil) == [1055]
  end

  defp discards(steps), do: Enum.filter(steps, &(elem(&1, 0) == :discard))

  test "a falling block's spawn carries its state and its start" do
    body = Body.falling_block(block("gravel"), {1, 70, 2})
    assert Body.spawn_data(body) == block("gravel")
    assert {:falling_block_start_pos, {1, 70, 2}, {0, 0, 0}} in Body.values(body)
    assert {:ok, ^body} = Body.restore(Body.record(body))
  end
end
