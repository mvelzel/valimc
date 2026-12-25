defmodule Valimc.PackTagsTest do
  @moduledoc """
  Tags of data packs (VMC-008b1): how the files of packs lie over vanilla's, and
  that no module keeps vanilla's tags for itself. What vanilla makes of the same
  packs is stage `pack_tags`.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Valimc.Data.{Blocks, Facts, Tags}
  alias Valimc.Protocol.{Data, ItemTypes}
  alias Valimc.Storage.{DataPack, PackTags}

  @moduletag :tmp_dir

  @meta %{"pack" => %{"description" => "", "min_format" => 121, "max_format" => 121}}

  defp load(dir, packs, before \\ %{}) do
    for {name, meta, files} <- packs, {file, form} <- [{"pack.mcmeta", meta} | files] do
      path = Path.join([dir, "datapacks", name, file])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, if(is_binary(form), do: form, else: JSON.encode!(form)))
    end

    PackTags.load([%DataPack{id: "vanilla"} | DataPack.discover(dir)], before)
  end

  defp tag(values, more \\ %{}), do: Map.put(more, "values", values)
  defp items(names), do: Enum.map(names, &ItemTypes.id("minecraft:" <> &1))

  test "vanilla's own files make vanilla's tags, in every registry", %{tmp_dir: dir} do
    registries = Map.keys(Facts.read!("registry/tag_files.json")["tags"])

    files =
      for "minecraft:" <> name <- registries, do: {"data/t/tags/#{name}/own.json", tag([])}

    tags = load(dir, [{"empty", @meta, files}])
    assert length(registries) == 20

    # The two of the client's screen for a new world, which no server is asked for.
    left_out = ~w(minecraft:worldgen/flat_level_generator_preset minecraft:worldgen/world_preset)
    assert Enum.sort(Map.keys(tags)) == Enum.sort(registries -- left_out)

    for {registry, tags} <- tags do
      assert {[], tags} = Map.pop!(tags, "t:own")
      assert tags == Tags.vanilla()[registry], registry
    end
  end

  test "packs add to a tag, replace it, hide it and reach the tags that hold it", %{tmp_dir: dir} do
    hide = [%{"namespace" => "minecraft", "path" => "tags/item/coals.json"}]

    low = [
      {"data/minecraft/tags/item/oak_logs.json", tag(["stick"])},
      {"data/minecraft/tags/block/sand.json", tag(["stone"])},
      {"data/t/tags/item/maybe.json",
       tag([%{"id" => "t:nothing", "required" => false}, "#t:deep/er", "bone"])},
      {"data/t/tags/item/deep/er.json", tag(["#minecraft:coals"])},
      {"data/t/tags/item/strict.json", tag(["bone", "t:nothing", "#t:nowhere"])},
      {"data/t/tags/item/broken.json", "[]"},
      {"data/t/tags/item/no_json.json", "{"},
      {"data/t/tags/mob_effect/own.json", tag(["speed"])}
    ]

    high = [
      {"data/minecraft/tags/block/sand.json", tag(["dirt"], %{"replace" => true})},
      {"data/minecraft/tags/item/coals.json", tag(["flint"])}
    ]

    log =
      capture_log(fn ->
        send(
          self(),
          load(dir, [
            {"1", @meta, low},
            {"2", Map.put(@meta, "filter", %{"block" => hide}), high}
          ])
        )
      end)

    assert_received %{"minecraft:item" => items, "minecraft:block" => blocks} = tags

    assert items["minecraft:oak_logs"] ==
             Tags.vanilla()["minecraft:item"]["minecraft:oak_logs"] ++ items(["stick"])

    assert hd(items(["stick"])) in items["minecraft:logs_that_burn"]
    assert blocks["minecraft:sand"] == [Blocks.id("dirt")]
    assert items["minecraft:coals"] == items(["flint"])
    assert items["t:maybe"] == items(["flint", "bone"])
    refute is_map_key(items, "t:strict")
    assert items["t:broken"] == []
    refute is_map_key(items, "t:no_json")

    assert log =~
             "Couldn't load tag t:strict as it is missing following references: " <>
               "t:nothing (from file/1), #t:nowhere (from file/1)"

    assert log =~
             "Couldn't read tag list t:broken from t:tags/item/broken.json in data pack file/1"

    # A registry vanilla has no tags of is sent as any other; the server's own are not.
    assert tags["minecraft:mob_effect"] == %{"t:own" => [0]}
    assert Data.update_tags(tags) =~ "minecraft:mob_effect"
    refute Data.update_tags(tags) =~ "villager_trade"
  end

  test "every `tagged` value is worked out again for other tags" do
    tags = put_in(Tags.vanilla(), ["minecraft:item", "minecraft:beacon_payment_items"], [7])
    prepared = Tags.prepare(tags)

    tagged =
      for file <- Path.wildcard("lib/**/*.ex"),
          file != "lib/valimc/data/tags.ex",
          name <- Regex.scan(~r/^  tagged (\w+)\(tags\)/m, File.read!(file)),
          do: name

    assert map_size(prepared) - 1 == length(tagged)
    assert prepared.tags == tags
    assert Tags.prepare(Tags.vanilla()) == nil
  end

  # Code of a module's body runs while it compiles, so tags it reads are vanilla's
  # for good; and `Tags.vanilla/0` is vanilla's anywhere.
  test "only `tagged` reads tags while a module compiles" do
    kept =
      for file <- Path.wildcard("lib/**/*.ex"),
          file != "lib/valimc/data/tags.ex",
          {line, call} <- file |> File.read!() |> Code.string_to_quoted!() |> reads(),
          do: "#{file}:#{line} #{call}"

    assert kept == [],
           "these keep vanilla's tags whatever a pack says; use `Valimc.Data.Tags.tagged/2`"
  end

  # What is right to be vanilla's: generation, whose packs have a path of their own
  # (`mix valimc.worldgen_packs`), the test for "no pack changed them", and the
  # names of vanilla's damage tags.
  @vanilla_meant ~w(blocks/loot commands/datapacks protocol/damage_types storage/pack_tags worldgen)

  test "`Tags.vanilla/0` is asked for where it is meant" do
    asking =
      for file <- Path.wildcard("lib/**/*.ex"),
          file != "lib/valimc/data/tags.ex",
          File.read!(file) =~ ~r/Tags\.vanilla\(\)|"(protocol|registry)\/\w*tag\w*\.json"/,
          do: file

    assert Enum.sort(asking) == Enum.map(@vanilla_meant, &"lib/valimc/#{&1}.ex")
  end

  @asked %{
    Tags: [:current, :ids, :block_states, :sets, :complete],
    Data: [:tags],
    Registries: [:tag, :members, :named],
    EntityTypes: [:tag?, :tagged?],
    DamageTypes: [:tag?]
  }

  defp reads({kind, _, _}) when kind in [:def, :defp, :defmacro, :defmacrop, :tagged], do: []

  defp reads({{:., _, [{:__aliases__, _, name}, fun]}, meta, args}) do
    module = List.last(name)
    more = reads(args)

    if fun in Map.get(@asked, module, []),
      do: [{meta[:line], "#{module}.#{fun}"} | more],
      else: more
  end

  defp reads({left, _, right}), do: reads(left) ++ reads(right)
  defp reads({left, right}), do: reads(left) ++ reads(right)
  defp reads(list) when is_list(list), do: Enum.flat_map(list, &reads/1)
  defp reads(_), do: []
end
