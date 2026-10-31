defmodule Valimc.Entity.Raiders do
  @moduledoc """
  What raiders carry that ValiMC makes rather than generates (VMC-044d1):
  the ominous banner (`Raid.getOminousBannerInstance`), a white banner with
  vanilla's eight pattern layers, its patterns hidden from the tooltip, the
  ominous banner's name and uncommon rarity. Native raiders read it from the
  mob facts (`MobFacts.install!/0`); a patrol's captain wears it.
  """
  alias Valimc.Protocol.{ItemStack, TooltipDisplay}

  @layers [
    {"minecraft:rhombus", "cyan"},
    {"minecraft:stripe_bottom", "light_gray"},
    {"minecraft:stripe_center", "gray"},
    {"minecraft:border", "light_gray"},
    {"minecraft:stripe_middle", "black"},
    {"minecraft:half_horizontal", "light_gray"},
    {"minecraft:circle", "light_gray"},
    {"minecraft:border", "black"}
  ]

  @doc "The ominous banner."
  def ominous_banner do
    %{
      ItemStack.new("minecraft:white_banner")
      | components: %{
          "minecraft:banner_patterns" =>
            for({pattern, color} <- @layers, do: %{"color" => color, "pattern" => pattern}),
          "minecraft:tooltip_display" => %TooltipDisplay{
            hide: false,
            hidden: MapSet.new(["minecraft:banner_patterns"])
          },
          "minecraft:item_name" =>
            {:compound, %{"translate" => {:string, "block.minecraft.ominous_banner"}}},
          "minecraft:rarity" => 1
        }
    }
  end
end
