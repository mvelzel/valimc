defmodule Valimc.MobListTest do
  @moduledoc """
  What a family says it registers for its AI (`mob_oracle_ai_list`,
  VMC-043n), which the `mob_list` stage compares with vanilla's.
  """
  use ExUnit.Case, async: true
  import Valimc.Native, only: [mob_oracle_ai_list: 2]

  test "a goal mob lists goals by priority, a brain mob activities, a stranger nothing" do
    assert {goals, targets, nil} = mob_oracle_ai_list("minecraft:blaze", [])
    assert {4, "BlazeAttackGoal", 3, true} in goals
    assert Enum.any?(targets, &match?({1, "HurtByTargetGoal", _, true}, &1))
    # Named as vanilla's but not built.
    assert Enum.any?(goals, &match?({_, "MoveTowardsRestrictionGoal", _, false}, &1))

    assert {[], [], {5, activities}} = mob_oracle_ai_list("minecraft:piglin", [])

    assert {"fight", ["attack_target:value_present"], ["attack_target"], [_ | _]} =
             List.keyfind(activities, "fight", 0)

    assert mob_oracle_ai_list("minecraft:giant", []) == nil
  end

  test "a villager's work is its trade's" do
    of = fn data ->
      {_, _, {_, activities}} = mob_oracle_ai_list("minecraft:villager", data)
      for {name, _, _, behaviors} <- activities, into: %{}, do: {name, behaviors}
    end

    refute of.([])["work"] == of.([{"profession", "minecraft:farmer"}])["work"]
    assert Map.has_key?(of.([{"age", -24_000}]), "play")
  end
end
