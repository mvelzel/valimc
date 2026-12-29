# Every tag vanilla's server code names is one that ours names too, or a definition
# it reads, so that a pack's tag counts there (VMC-008b4). The rest is listed with why.
#
# A name found says that a rule asks the tag, not that every rule does: the stages
# `tagged_*` and `tag_facts_*` compare what comes of them.
#
#   mix run --no-start scripts/check_tag_uses.exs USES
[uses] = System.argv()
uses = uses |> File.read!() |> JSON.decode!()

# What needs no rule of ours, by registry and name (a `*` ends a prefix).
unasked = %{
  "banner_pattern/pattern_item/*" =>
    "an item's own component names it (`provides_banner_patterns`)",
  "block/copper_chests" =>
    "asked by copper golems; a chest keeps what it holds whatever is in it",
  "block/face_occluding_ice_blocks" => "only which faces of ice a client draws",
  "block/fox_immune_to" => "`TagFacts.patch/3` makes it of the type (`spawn_facts.json`)",
  "block/impermeable" => "only for the drops a client shows under a hive",
  "block/polar_bear_immune_to" => "as `fox_immune_to`",
  "block/required_for_poplar_leaf_ambience" => "only what a client hears",
  "block/snow_golem_immune_to" => "as `fox_immune_to`",
  "block/stray_immune_to" => "as `fox_immune_to`",
  "block/triggers_ambient_desert_dry_vegetation_block_sounds" => "only what a client hears",
  "block/triggers_ambient_desert_sand_block_sounds" => "only what a client hears",
  "block/triggers_ambient_dried_ghast_block_sounds" => "only what a client hears",
  "block/triggers_ambient_ice_block_sounds" => "only what a client hears",
  "block/triggers_ambient_ice_crystal_sounds" => "only what a client hears",
  "block/wither_skeleton_immune_to" => "as `fox_immune_to`",
  "enchantment/tooltip_order" => "only how a client orders a tooltip",
  "item/repairs_*" => "an item's own component names it (`repairable`)",
  "worldgen/biome/without_zombie_sieges" => "there are no zombie sieges"
}

# The strings, words of `~w` and atoms of Elixir code, without its docs and comments.
elixir = fn file ->
  {_, found} =
    file
    |> File.read!()
    |> Code.string_to_quoted!()
    |> Macro.prewalk([], fn
      {doc, _, [text]}, found when doc in [:doc, :moduledoc, :typedoc] and is_binary(text) ->
        {nil, found}

      text, found when is_binary(text) ->
        {text, String.split(text) ++ found}

      atom, found when is_atom(atom) ->
        {atom, [Atom.to_string(atom) | found]}

      node, found ->
        {node, found}
    end)

  found
end

# The strings of Rust code; generation reads its tags on a path of its own, but for
# the table of blocks and the sculk that catalysts spread.
rust = fn file ->
  code = file |> File.read!() |> String.replace(~r{//.*$}m, "")
  for [_, text] <- Regex.scan(~r/"([^"\\\n]*)"/, code), do: text
end

generation = fn file ->
  String.contains?(file, "/worldgen/") and Path.basename(file) not in ["blocks.rs", "sculk.rs"]
end

plain = fn name -> name |> String.trim_leading("#") |> String.replace_prefix("minecraft:", "") end

named =
  Enum.concat(
    Enum.flat_map(Path.wildcard("lib/**/*.ex"), elixir),
    "native/*/src/**/*.rs" |> Path.wildcard() |> Enum.reject(generation) |> Enum.flat_map(rust)
  )
  |> MapSet.new(plain)

# `#tag` in the definitions the server reads, and what the oracles noted of vanilla's own.
defined =
  for file <- Path.wildcard("priv/{loot,physics,protocol,registry}/*.json"),
      text = File.read!(file),
      form =
        if(Path.basename(file) in ["tag_sources.json", "tag_classes.json"],
          do: ~r/"(?:minecraft:|block\/|fluid\/)([a-z0-9_\/]+)"/,
          else: ~r/"#minecraft:([a-z0-9_\/]+)"/
        ),
      [_, name] <- Regex.scan(form, text),
      into: MapSet.new(),
      do: name

# `worldgen/biome/x` is tag `x` of registry `worldgen/biome`.
tag = fn use ->
  case String.split(use, "/", parts: 3) do
    ["worldgen", _, name] -> name
    [_ | name] -> Enum.join(name, "/")
  end
end

listed? = fn use, why ->
  Enum.any?(why, fn {pattern, _} ->
    if String.ends_with?(pattern, "*"),
      do: String.starts_with?(use, String.trim_trailing(pattern, "*")),
      else: use == pattern
  end)
end

# What an animal eats is named by its type (`TagFacts`).
food? = fn use -> use =~ ~r{^item/\w+_food$} end
# What a tool is made of repairs it: a component as `repairs_*`.
material? = fn use -> use =~ ~r{^item/\w+_tool_materials$} end
# Generation has packs of its own (`mix valimc.worldgen_packs`), and with it what a
# sapling's tree or a mushroom grown huge may replace.
generated? = fn by -> Enum.all?(by, &String.starts_with?(&1, "world/level/levelgen/")) end

asked? = fn use, by ->
  tag.(use) in named or tag.(use) in defined or food?.(use) or material?.(use) or
    generated?.(by)
end

missing = for {use, by} <- uses, not asked?.(use, by), not listed?.(use, unasked), do: {use, by}

for {use, by} <- missing,
    do: IO.puts("no rule asks ##{use}, which #{Enum.join(by, ", ")} does")

stale =
  for {pattern, _} = why <- unasked,
      not Enum.any?(uses, fn {use, _} -> listed?.(use, [why]) end),
      do: pattern

if missing != [] or stale != [],
  do: raise("#{length(missing)} tags without a rule; not named by vanilla: #{inspect(stale)}")

IO.puts("PASS: #{map_size(uses)} tags of vanilla's server code are asked or accounted for")
