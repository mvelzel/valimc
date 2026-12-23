defmodule Valimc.World.Scoreboard.Criteria do
  @moduledoc """
  Objective criteria (VMC-052b), vanilla's `ObjectiveCriteria`: the custom
  ones, and one per statistic (`minecraft.mined:minecraft.stone`). A
  criterion is its name; statistics are named by their registries, so
  `parse/1` gives a shortened name (`mined:stone`) its full one.
  """
  alias Valimc.Data.{BuiltinRegistries, EntityTypes}
  alias Valimc.Text.Identifier

  @colors ~w(black dark_blue dark_green dark_aqua dark_red dark_purple gold gray
             dark_gray blue green aqua red light_purple yellow white)
  # Written only by the game: `/scoreboard players set` refuses them.
  @read_only ~w(health food air armor xp level)
  @custom ~w(dummy trigger deathCount playerKillCount totalKillCount) ++
            @read_only ++
            Enum.map(@colors, &"teamkill.#{&1}") ++ Enum.map(@colors, &"killedByTeam.#{&1}")

  @doc "Vanilla's team colours, in id order."
  def colors, do: @colors

  def read_only?(criterion), do: criterion in @read_only

  @doc "`integer` or `hearts`: how the tab list draws the scores of a new objective."
  def render("health"), do: :hearts
  def render(_criterion), do: :integer

  @doc "`ObjectiveCriteria.byName`: `{:ok, name}` or `:error`."
  def parse(name) when name in @custom, do: {:ok, name}

  def parse(name) do
    with [type, value] <- String.split(name, ":", parts: 2),
         {:ok, "minecraft:" <> type} <- identifier(type),
         {:ok, value} <- identifier(value),
         true <- statistic?(type, value) do
      {:ok, statistic(type, value)}
    else
      _ -> :error
    end
  end

  @doc "The criterion of a statistic: its type without namespace, and its value's id."
  def statistic(type, value), do: "minecraft.#{type}:#{String.replace(value, ":", ".")}"

  @doc "Whether vanilla has the statistic `type` (`mined`, `custom`, ...) of `value`."
  def statistic?("mined", "minecraft:" <> block), do: Valimc.Data.Blocks.id(block) != nil

  def statistic?(type, value) when type in ~w(crafted used broken picked_up dropped),
    do: Valimc.Protocol.Registries.item_id(value) != nil

  def statistic?(type, value) when type in ~w(killed killed_by),
    do: EntityTypes.fetch(value) != nil

  def statistic?("custom", value), do: BuiltinRegistries.id("minecraft:custom_stat", value) != nil
  def statistic?(_type, _value), do: false

  # `Identifier.bySeparator(_, '.')`.
  defp identifier(text), do: text |> String.replace(".", ":", global: false) |> Identifier.parse()
end
