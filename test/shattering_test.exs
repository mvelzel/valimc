defmodule Valimc.ShatteringTest do
  @moduledoc """
  What a projectile's hit does to the block (VMC-097b, VMC-097a): a chorus
  flower and a decorated pot break, dripstone under a fast trident, while
  `projectiles_can_break_blocks` and, for a mob's, `mob_griefing` hold;
  amethyst chimes and stays.
  """
  use ExUnit.Case, async: false
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Projectile, Store}
  alias Valimc.TestScope
  alias Valimc.World.{GameRules, Region}

  setup do
    nonce = System.unique_integer([:positive])
    a = {103_000 + rem(nonce, 3_333) * 3, 2310}
    base = Path.join(System.tmp_dir!(), "valimc-shatter-#{nonce}")

    TestScope.isolate([a],
      world_path: base,
      region_ticks: :manual,
      regionizer: false,
      item_simulation: true,
      # A flower that grows is a chorus plant.
      random_tick_speed: 0
    )

    on_exit(fn ->
      for rule <- [:mob_griefing, :projectiles_can_break_blocks], do: GameRules.set(rule, true)
      for {pid, _} <- Valimc.TestWorld.registered(a), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(a)
    TestScope.simulate(owner, a)
    {ax, az} = a
    %{owner: owner, x: ax * 128 + 20, z: az * 128 + 20}
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  @player %{uuid: <<501::128>>, id: 900, player: true, type: "minecraft:player"}
  @mob %{uuid: <<502::128>>, id: 901, player: false, type: "minecraft:skeleton"}

  # A shot that meets `block` in the next tick, and what then stands and lies there.
  defp shoot(c, block, type \\ "minecraft:arrow", owner \\ @player, speed \\ 2.0) do
    n = System.unique_integer([:positive])
    # A column of its own, so that no earlier shot's drops fall past it.
    shot = Process.get(:shots, 0)
    Process.put(:shots, shot + 1)
    at = {c.x + 12 * rem(shot, 4), 90, c.z + 12 * div(shot, 4)}
    {x, y, z} = at
    set(c.owner, %{{x, y - 1, z} => Blocks.default_state("end_stone"), at => block})
    # Straight down onto its top: every shape here reaches the cell's middle.
    body = %{Projectile.new(type, owner) | no_gravity: true, velocity: {0.0, -speed, 0.0}}
    record = Store.body_record(body, <<n::128>>, {x + 0.5, y + 1.2, z + 0.5})
    :ok = Region.drop_items(c.owner, [record])
    {:ok, _} = Region.step(c.owner, 2)

    items =
      for {_, %{kind: :item, stack: stack, entity: e}} <-
            Valimc.TestRegion.section(c.owner).entities.store.entries,
          abs(e.x - x) < 1.5 and abs(e.y - y) < 2 and abs(e.z - z) < 1.5,
          do: {stack.item_id, stack.count}

    {Valimc.TestBlocks.get(at), Enum.sort(items)}
  end

  defp item(name), do: Valimc.Protocol.Data.item(name)

  @air Blocks.default_state("air")

  test "flowers, pots and spikes break as vanilla's do", c do
    flower = Blocks.default_state("chorus_flower")
    pot = Blocks.default_state("decorated_pot")
    spike = Blocks.default_state("pointed_dripstone")
    assert shoot(c, flower) == {@air, [{item("chorus_flower"), 1}]}
    assert {@air, bricks} = shoot(c, pot, "minecraft:egg")
    assert Enum.sum_by(bricks, &elem(&1, 1)) == 4
    assert Enum.all?(bricks, &(elem(&1, 0) == item("brick")))

    # An ender pearl is no impact projectile; an arrow does not break stone.
    assert {^spike, []} = shoot(c, spike)
    assert {^spike, []} = shoot(c, spike, "minecraft:trident", @player, 0.5)
    assert shoot(c, spike, "minecraft:trident") == {@air, [{item("pointed_dripstone"), 1}]}

    for crystal <- ~w(amethyst_block amethyst_cluster) do
      chime = Blocks.default_state(crystal)
      assert {^chime, []} = shoot(c, chime)
    end
  end

  test "the rules keep them whole", c do
    flower = Blocks.default_state("chorus_flower")
    assert {@air, _} = shoot(c, flower, "minecraft:arrow", @mob)
    GameRules.set(:mob_griefing, false)
    assert {^flower, []} = shoot(c, flower, "minecraft:arrow", @mob)
    assert {@air, _} = shoot(c, flower)
    GameRules.set(:projectiles_can_break_blocks, false)
    assert {^flower, []} = shoot(c, flower)
  end
end
