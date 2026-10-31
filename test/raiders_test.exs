defmodule Valimc.RaidersTest do
  @moduledoc """
  The ominous banner (VMC-044d1) is the stack `/give` makes of vanilla's
  `Raid.getBannerComponentPatch` (stage `hostile_spawns` checks a captain
  wears it and always drops it).
  """
  use ExUnit.Case, async: true

  alias Valimc.Commands.Parser.ItemInput
  alias Valimc.Entity.Raiders
  alias Valimc.Text.Reader

  test "the ominous banner is vanilla's" do
    snbt =
      ~s(minecraft:white_banner[banner_patterns=[{pattern:"minecraft:rhombus",color:"cyan"},) <>
        ~s({pattern:"minecraft:stripe_bottom",color:"light_gray"},{pattern:"minecraft:stripe_center",color:"gray"},) <>
        ~s({pattern:"minecraft:border",color:"light_gray"},{pattern:"minecraft:stripe_middle",color:"black"},) <>
        ~s({pattern:"minecraft:half_horizontal",color:"light_gray"},{pattern:"minecraft:circle",color:"light_gray"},) <>
        ~s({pattern:"minecraft:border",color:"black"}],tooltip_display={hidden_components:["minecraft:banner_patterns"]},) <>
        ~s(item_name={translate:"block.minecraft.ominous_banner"},rarity="uncommon"])

    {input, _} = ItemInput.parse_stack(Reader.new(snbt))
    banner = Raiders.ominous_banner()
    assert {banner.item_id, banner.components} == {input.item_id, input.components}
  end
end
