defmodule Valimc.PackTagsTest do
  @moduledoc """
  Tags of data packs (VMC-008b1): how the files of packs lie over vanilla's, and
  that no module keeps vanilla's tags for itself. What vanilla makes of the same
  packs is stage `pack_tags`.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Valimc.Data.{Blocks, Facts, TagFacts, Tags}
  alias Valimc.Protocol.{Data, ItemTypes}
  alias Valimc.Storage.{DataPack, PackTags}
  alias Valimc.World.BlockRules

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

  # Facts are as generated under vanilla's tags without a look at what `patch/3`
  # makes; that it makes the same is what makes it right for others.
  test "generated facts worked out again for vanilla's tags are what vanilla generates" do
    for file <- TagFacts.files() do
      facts = Facts.read!(file)
      assert TagFacts.patch(file, facts, Tags.vanilla()) == facts, file
    end
  end

  # The table's last class is then without a state (`Partition::parse`).
  test "what a tag no longer holds up falls, also when nothing is left in it" do
    [dandelion, stone, grass] = Enum.map(~w(dandelion stone grass_block), &Blocks.default_state/1)

    stands = fn blocks ->
      tags = put_in(Tags.vanilla(), ["minecraft:block", "minecraft:supports_vegetation"], blocks)
      _ = BlockRules.native()
      rules = BlockRules.build(Tags.complete(tags))
      cases = for below <- [stone, grass], do: {dandelion, 0, [{0, -1, 0, below}], 15}
      {:ok, {results, []}} = Valimc.Native.rules_support_cases(rules, cases, [])
      results
    end

    assert stands.([Blocks.id("stone")]) == [{true, 0}, {false, -1}]
    assert stands.([]) == [{false, -1}, {false, -1}]
  end

  test "every `tagged` value is worked out again for other tags" do
    tags = put_in(Tags.vanilla(), ["minecraft:item", "minecraft:beacon_payment_items"], [7])
    prepared = Tags.prepare(tags)

    tagged =
      for file <- Path.wildcard("lib/**/*.ex"),
          file != "lib/valimc/data/tags.ex",
          name <- Regex.scan(~r/^  tagged[ (](\w+)\(tags\)/m, File.read!(file)),
          do: name

    assert map_size(prepared) - 1 == length(tagged)
    assert prepared.tags == tags
    assert Tags.prepare(Tags.vanilla()) == nil
  end

  @asked for {module, functions} <- %{
               Tags => [:current, :ids, :block_states, :sets, :complete],
               TagFacts => [:read!, :names],
               Data => [:tags],
               Valimc.Protocol.Registries => [:tag, :members, :named],
               Valimc.Data.EntityTypes => [:tag?, :tagged?],
               Valimc.Protocol.DamageTypes => [:tag?]
             },
             function <- functions,
             into: MapSet.new(),
             do: {module, function}

  # What reaches a tag on another path than the one taken here: the falling flag has
  # no tag in it, vanilla's recipes are those of a world without packs, vanilla's
  # criteria keep the names of their tags, and default names hold no item.
  @harmless [
    {"lib/valimc/blocks.ex", "Valimc.Data.BlockFacts.flag?"},
    {"lib/valimc/menus/recipes.ex", "Valimc.Menus.Recipes.Parser.parse"},
    {"lib/valimc/player/advancements/facts.ex", "Valimc.Player.Advancements.Predicate.compile"},
    {"lib/valimc/protocol/item_types.ex", "Valimc.Text.Codec.take"},
    {"lib/valimc/protocol/item_types.ex", "Valimc.Text.Codec.identity_key"}
  ]

  # Code of a module's body runs while it compiles, so tags it reads are vanilla's
  # for good; and `Tags.vanilla/0` is vanilla's anywhere. A function whose value
  # follows the tags is as good as the tags themselves, in whatever module it is.
  test "only `tagged` reads tags while a module compiles" do
    files =
      for file <- Path.wildcard("lib/**/*.ex"),
          file != "lib/valimc/data/tags.ex",
          do: {file, file |> File.read!() |> Code.string_to_quoted!()}

    asked = files |> Enum.flat_map(&functions(elem(&1, 1))) |> following(@asked)
    assert {Valimc.Data.VillageFacts, :village_pois} in asked

    kept =
      for {file, code} <- files,
          {line, call} <- reads(code, aliases(code), asked),
          {file, call} not in @harmless,
          do: "#{file}:#{line} #{call}"

    assert kept == [],
           "these keep vanilla's tags whatever a pack says; use `Valimc.Data.Tags.tagged/2`:\n" <>
             Enum.join(kept, "\n")
  end

  # What is right to be vanilla's: generation, whose packs have a path of their own
  # (`mix valimc.worldgen_packs`), the tests for "no pack changed them", the names of
  # vanilla's damage tags, the ids in its items' own components and the kinds of
  # particles, which no pack adds to.
  @vanilla_meant ~w(blocks/loot commands/datapacks commands/loot_data data/tag_classes
                     data/tag_facts protocol/damage_types protocol/item_defaults
                     protocol/registry_formats/particle storage/pack_registries storage/pack_tags worldgen)

  test "`Tags.vanilla/0` is asked for where it is meant" do
    asking =
      for file <- Path.wildcard("lib/**/*.ex"),
          file != "lib/valimc/data/tags.ex",
          File.read!(file) =~ ~r/Tags\.vanilla\(\)|"(protocol|registry)\/\w*tag\w*\.json"/,
          do: file

    assert Enum.sort(asking) == Enum.map(@vanilla_meant, &"lib/valimc/#{&1}.ex")
  end

  # The functions among `functions` that read what `asked` reads, and `asked`.
  defp following(functions, asked) do
    more =
      for {function, calls} <- functions,
          function not in asked,
          Enum.any?(calls, &(&1 in asked)),
          into: asked,
          do: function

    if more == asked, do: asked, else: following(functions, more)
  end

  # Every function of a file as `{{module, name}, what it calls}`.
  defp functions({:defmodule, _, [{:__aliases__, _, name}, [do: body]]} = code) do
    {module, aliases} = {Module.concat(name), aliases(code)}

    {_, found} =
      Macro.prewalk(body, [], fn
        {:tagged, _, [{name, _, _} | _]}, found ->
          {nil, [{{module, name}, [{Tags, :current}]} | found]}

        {kind, _, [head | body]}, found when kind in [:def, :defp] ->
          {nil, [{{module, called(head)}, calls(body, module, aliases)} | found]}

        node, found ->
          {node, found}
      end)

    found
  end

  defp functions(_), do: []

  defp called({:when, _, [head | _]}), do: called(head)
  defp called({name, _, _}), do: name

  defp calls(code, module, aliases) do
    {_, found} =
      Macro.prewalk(code, [], fn
        {{:., _, [{:__aliases__, _, name}, fun]}, _, _} = node, found ->
          {node, [{full(name, aliases), fun} | found]}

        {fun, _, args} = node, found when is_atom(fun) and is_list(args) ->
          {node, [{module, fun} | found]}

        node, found ->
          {node, found}
      end)

    found
  end

  # What the short names of a file stand for.
  defp aliases(code) do
    {_, found} =
      Macro.prewalk(code, %{}, fn
        {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, names}]} = node, found ->
          {node, for({_, _, name} <- names, into: found, do: {List.last(name), base ++ name})}

        {:alias, _, [{:__aliases__, _, name}, [as: {:__aliases__, _, [as]}]]} = node, found ->
          {node, Map.put(found, as, name)}

        {:alias, _, [{:__aliases__, _, name}]} = node, found ->
          {node, Map.put(found, List.last(name), name)}

        node, found ->
          {node, found}
      end)

    found
  end

  defp full([first | rest], aliases) when is_atom(first),
    do: Module.concat(Map.get(aliases, first, [first]) ++ rest)

  defp full(_, _), do: nil

  defp reads({kind, _, _}, _, _) when kind in [:def, :defp, :defmacro, :defmacrop, :tagged],
    do: []

  defp reads({{:., _, [{:__aliases__, _, name}, fun]}, meta, args}, aliases, asked) do
    more = reads(args, aliases, asked)
    module = full(name, aliases)

    if {module, fun} in asked,
      do: [{meta[:line], "#{inspect(module)}.#{fun}"} | more],
      else: more
  end

  defp reads({left, _, right}, aliases, asked),
    do: reads(left, aliases, asked) ++ reads(right, aliases, asked)

  defp reads({left, right}, aliases, asked),
    do: reads(left, aliases, asked) ++ reads(right, aliases, asked)

  defp reads(list, aliases, asked) when is_list(list),
    do: Enum.flat_map(list, &reads(&1, aliases, asked))

  defp reads(_, _, _), do: []
end
