defmodule Valimc.WorldAttributesTest do
  use ExUnit.Case, async: true
  alias Valimc.Data.{AttributeValues, Tags}
  alias Valimc.World.Attributes

  @activity "minecraft:gameplay/villager_activity"
  @clock "minecraft:overworld"

  test "a biome that turns something off is told apart: no patrols among mushrooms" do
    biome = Valimc.Data.Registries.id("minecraft:worldgen/biome", "minecraft:mushroom_fields")
    moment = %{clocks: %{@clock => 200_000}, rain: 0.0, thunder: 0.0}
    patrols = "minecraft:gameplay/can_pillager_patrol_spawn"
    assert {true, [{^biome, false}]} = Attributes.everywhere_in(@clock, patrols, moment)
  end

  # What spawns is in the spawn kernel for every turn, and those of a test's
  # own timelines (VMC-053r7) come after the dimension's.
  test "turns with more timelines give what the added ones say, and else what was" do
    frames = [
      %{"ticks" => 0, "value" => "minecraft:play"},
      %{"ticks" => 400, "value" => "minecraft:ride"}
    ]

    track = AttributeValues.track("activity", %{"keyframes" => frames}, 1000)
    added = %{@activity => [{@clock, track}]}
    tags = Tags.complete(Tags.current())
    plain = Attributes.turns(@clock, @activity, [0], tags)
    more = Attributes.turns(@clock, @activity, [0], tags, added)
    assert length(more) == 2 * length(plain)

    for ticks <- 0..24_000//97 do
      moment = %{clocks: %{@clock => ticks}, rain: 0.0, thunder: 0.0}
      now = Enum.at(plain, Attributes.turn(@clock, @activity, moment))
      assert now[0] == Attributes.value_in(@clock, @activity, 0, moment)

      with_added = Enum.at(more, Attributes.turn(@clock, @activity, moment, added))
      expected = if rem(ticks, 1000) < 400, do: "minecraft:play", else: "minecraft:ride"
      assert with_added[0] == expected
    end

    assert Attributes.added(:the_end) == %{}
  end
end
