defmodule Valimc.LootTest do
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Loot
  alias Valimc.Protocol.{ItemData, ItemStack}

  test "an exploration map takes the next map id and marks the structure it finds" do
    assert {:ok, fill, 1} =
             Loot.fill(
               "minecraft:chests/shipwreck_map",
               2_520_033_817_095_647_977,
               {291, 232, 401},
               biome: "minecraft:plains",
               structures: [{"*", {-53, 64, -3}}],
               next_map: 0
             )

    [map] =
      fill |> Tuple.to_list() |> Enum.filter(&(&1 && ItemStack.component(&1, "minecraft:map_id")))

    assert ItemStack.component(map, "minecraft:map_id") == 0

    assert ItemStack.component(map, "minecraft:map_decorations") == [
             {"+", "minecraft:red_x", -53.0, -3.0, 180.0}
           ]

    # Persistent only: the decorations never reach the network, the map id does.
    assert {:ok, sent} = map |> ItemStack.encode() |> IO.iodata_to_binary() |> ItemStack.decode()
    assert sent.components == Map.delete(map.components, "minecraft:map_decorations")
    assert ItemData.stack(ItemData.tag(map)) == {:ok, map}
  end

  # `/loot` against vanilla's own draws: the command scripts of the oracle.
  test "a random sequence's state draws and moves on (VMC-053q5)" do
    state = {1234, 5678}
    break = %{state: Valimc.Data.Blocks.default_state("gravel"), entity: true}
    death = %{killed_by_player: true}

    for draw <- [
          &Loot.items("minecraft:gameplay/fishing", &1, {0, 0, 0}),
          &Loot.entity_drops("minecraft:entities/cow", &1, {0, 0, 0}, death),
          &Loot.block_drops("minecraft:blocks/gravel", &1, {0, 0, 0}, break)
        ] do
      assert {:ok, [_ | _], {lo, hi} = next} = draw.(state)
      assert next != state and is_integer(lo) and is_integer(hi)
      assert draw.(state) == draw.(state)
      assert {:ok, _, last} = draw.(next)
      assert last != next
    end
  end
end
