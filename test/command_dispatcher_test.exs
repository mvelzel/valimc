defmodule Valimc.CommandDispatcherTest do
  use ExUnit.Case, async: true
  # Parsing is pure; the commands oracle stage compares it with vanilla's dispatcher.
  alias Valimc.Text.{Error, Reader}
  alias Valimc.Commands.Source
  alias Valimc.Text

  defp parse(input, level \\ 4), do: Valimc.Commands.parse(input, Source.parse_only(level))

  test "operators parse vanilla commands; others neither parse nor see restricted ones" do
    assert {:ok, {Valimc.Commands.Players, :gamemode}, %{"gamemode" => :creative}, _} =
             parse("gamemode creative")

    assert {:error,
            %Error{message: {:compound, %{"translate" => {:string, "command.unknown.command"}}}}} =
             parse("gamemode creative", 0)

    assert {:ok, {Valimc.Commands.Chat, :help}, %{}, _} = parse("help", 0)
    refute Valimc.Commands.graph_payload(0) == Valimc.Commands.graph_payload(4)
    assert :binary.match(Valimc.Commands.graph_payload(0), "gamemode") == :nomatch
    assert :binary.match(Valimc.Commands.graph_payload(4), "gamemode") != :nomatch
    assert :binary.match(Valimc.Commands.graph_payload(0), "stats") != :nomatch
  end

  test "the reader counts UTF-16 code units like Java" do
    reader = Reader.new("é😀x")
    assert reader.size == 4
    assert Reader.slice(reader, 3, 4) == "x"
    assert Text.literal("a") == {:compound, %{"text" => {:string, "a"}}}
  end

  test "server suggestions name loot tables, which no client knows" do
    {23, 7, names} =
      Valimc.Commands.Suggestions.suggest("/loot spawn ~ ~ ~ loot fishing", Source.parse_only(4))

    assert "minecraft:gameplay/fishing" in names and "minecraft:gameplay/fishing/junk" in names
  end

  test "server suggestions name structures, their tags, pools and features, which no client knows" do
    names = fn text ->
      {_, _, names} = Valimc.Commands.Suggestions.suggest(text, Source.parse_only(4))
      names
    end

    assert "minecraft:abandoned_camp_snowy_taiga" in names.("/locate structure camp")
    assert "#minecraft:village" in names.("/locate structure ")
    assert "#minecraft:village" in names.("/locate structure #vill")
    assert "minecraft:village_snowy" in names.("/place structure village")
    refute "#minecraft:village" in names.("/place structure ")
    assert "minecraft:village/snowy/houses" in names.("/place jigsaw houses")
    assert "minecraft:ice_spike" in names.("/place feature ice_sp")
  end

  test "server suggestions answer ask_server time markers and timelines" do
    source = Source.parse_only(4)
    assert {10, 0, markers} = Valimc.Commands.Suggestions.suggest("/time set ", source)
    assert markers == ~w(minecraft:day minecraft:midnight minecraft:night minecraft:noon)

    assert {10, 1, ["minecraft:night", "minecraft:noon"]} =
             Valimc.Commands.Suggestions.suggest("/time set n", source)

    assert {12, 11, ["minecraft:day"]} =
             Valimc.Commands.Suggestions.suggest("/time query minecraft:d", source)

    assert {12, 0,
            [
              "gametime",
              "minecraft:day",
              "minecraft:early_game",
              "minecraft:moon",
              "minecraft:villager_schedule",
              "time"
            ]} =
             Valimc.Commands.Suggestions.suggest("/time query ", source)

    assert {_, _, []} =
             Valimc.Commands.Suggestions.suggest("/time of minecraft:the_end set ", source)

    assert {1, 4, ["time"]} = Valimc.Commands.Suggestions.suggest("/time", source)
    assert Valimc.Commands.Suggestions.matches_sub_str?("sch", "villager_schedule")
  end
end
