defmodule Valimc.LoomTest do
  @moduledoc "The loom's rules beside `check_loom.exs`'s replays (VMC-051f1)."
  use ExUnit.Case, async: true

  alias Valimc.Menus.Loom
  alias Valimc.Protocol.ItemStack

  @patterns "minecraft:banner_patterns"

  defp banner(layers, colour \\ "white") do
    list = List.duplicate(%{"pattern" => "minecraft:creeper", "color" => "red"}, layers)
    %{ItemStack.new("#{colour}_banner", 1) | components: %{@patterns => list}}
  end

  test "a banner of six layers takes no button, though a client sends one" do
    dye = ItemStack.new("red_dye")
    {_, offered} = Loom.slots_changed(Loom.fresh(), {banner(5), dye, nil})
    assert {:ok, {3, ^offered}} = Loom.choose({-1, offered}, {banner(5), dye, nil}, 3)
    assert :error = Loom.choose({-1, offered}, {banner(6), dye, nil}, 3)
    assert :error = Loom.choose({-1, offered}, {banner(5), dye, nil}, length(offered))
    assert :error = Loom.choose({-1, offered}, {banner(5), dye, nil}, -1)
    assert :error = Loom.choose({-1, []}, {nil, nil, nil}, 0)
  end

  test "a banner's name goes with its next pattern" do
    named = put_in(banner(1).components["minecraft:custom_name"], {:string, "Ship"})
    result = Loom.result({0, ["minecraft:skull"]}, {named, ItemStack.new("red_dye"), nil})
    assert result.components["minecraft:custom_name"] == {:string, "Ship"}
    assert length(result.components[@patterns]) == 2
  end
end
