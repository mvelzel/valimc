# VMC-008b3: support, survival, shape updates and placement under a pack's tags, as
# `TagClassOracle CASES cases` had them from a server with the same pack. The tables come from
# `TagFacts`; live play's support and placement answer through the block rules. Runs in
# `with_tag_pack.exs`.
alias Valimc.Data.{TagFacts, Tags}
[cases] = System.argv()
tags = Tags.complete(Tags.current())
cases = cases |> File.read!() |> JSON.decode!()
rules = Valimc.World.BlockRules.native()

numbers = fn text, at ->
  text |> String.split(at, trim: true) |> Enum.map(&String.to_integer/1)
end

cells = fn cells -> for [x, y, z, state] <- cells, do: {x, y, z, state} end

report = fn file, rows, wrong ->
  if rows == [], do: raise("#{file}: the pack changes nothing")
  for row <- Enum.take(wrong, 8), do: IO.puts("#{file}: #{inspect(row, limit: 60)}")
  if wrong != [], do: raise("#{file}: #{length(wrong)} of #{length(rows)} cases differ")
  length(rows)
end

# Live play's: survival in the light, and an update from each side (-2 where vanilla was not asked).
rows =
  for [state, light, alive | rest] <- cases["physics/support.json"],
      {updates, [at]} = Enum.split(rest, 6),
      {want, direction} <- Enum.with_index(updates),
      want != -2,
      do: {{state, direction, cells.(at), light}, {alive == 1, want}}

{:ok, {ours, []}} = Valimc.Native.rules_support_cases(rules, Enum.map(rows, &elem(&1, 0)), [])
wrong = for {{input, want}, ours} <- Enum.zip(rows, ours), ours != want, do: {input, want, ours}
support = report.("physics/support.json", rows, wrong)

# A table's entry for the cells: the class of each in its partition, one digit each.
class = fn partition, state ->
  runs = if is_map(partition), do: partition["runs"], else: partition
  [_, class] = runs |> Enum.chunk_every(2) |> Enum.take_while(&(hd(&1) <= state)) |> List.last()
  class
end

radix = fn
  %{"classes" => classes} -> classes
  runs -> (runs |> tl() |> Enum.take_every(2) |> Enum.max()) + 1
end

entry = fn table, rule, at ->
  rule = elem(table.rules, rule)
  at = Map.new(at, fn [x, y, z, state] -> {[x, y, z], state} end)

  Enum.zip(rule["offsets"], rule["partitions"])
  |> Enum.reduce(0, fn {offset, partition}, index ->
    partition = elem(table.partitions, partition)
    index * radix.(partition) + class.(partition, at[offset])
  end)
  |> then(&{rule["table"], &1})
end

table = fn file ->
  facts = TagFacts.read!(file, tags)

  {facts, %{partitions: List.to_tuple(facts["partitions"]), rules: List.to_tuple(facts["rules"])}}
end

# Decoration's survival.
{facts, survival} = table.("worldgen/survival.json")
rule_of = for [first, last, rule] <- facts["states"], s <- first..last, into: %{}, do: {s, rule}
rows = cases["worldgen/survival.json"]

wrong =
  for [state, _light, alive, at] = row <- rows,
      {bits, index} = entry.(survival, rule_of[state], at),
      :binary.at(bits, index) != ?0 + alive,
      do: row

decoration = report.("worldgen/survival.json", rows, wrong)

# Shape updates: the state it becomes, the ticks it asks for and what a draw makes of it.
{facts, shapes} = table.("worldgen/shapes.json")
rule_of = for [state | rules] <- facts["states"], into: %{}, do: {state, rules}
outcomes = List.to_tuple(facts["outcomes"])
rows = cases["worldgen/shapes.json"]

wrong =
  for [state, side, key, at] = row <- rows,
      {rules, index} = entry.(shapes, Enum.at(rule_of[state], side), at),
      [becomes, ticks | draws] = elem(outcomes, Enum.at(rules, index)),
      [want, want_ticks | want_draws] = String.split(key, "|"),
      want_ticks = want_ticks |> String.split(";", trim: true) |> Enum.map(&numbers.(&1, ",")),
      {becomes, Enum.sort(ticks), draws} !=
        {String.to_integer(want), Enum.sort(want_ticks), Enum.map(want_draws, &numbers.(&1, ","))},
      do: {row, becomes, ticks, draws}

updates = report.("worldgen/shapes.json", rows, wrong)

# Placement: what is written, with the first of what a draw can make of it; not how a
# scaffolding walks on ("s") or what a mossy carpet's sides become ("m").
rows =
  for [item, inputs, key, at] <- cases["physics/placement.json"], key not in ~w(s m) do
    key = if String.starts_with?(key, "r"), do: key |> String.split("|") |> Enum.at(1), else: key
    {{item, inputs, {0, 0, 0}, cells.(at)}, key}
  end

{:ok, ours} =
  Valimc.Native.rules_placement_cases(rules, Enum.map(rows, &elem(&1, 0)))

wrong =
  for {{input, key}, ours} <- Enum.zip(rows, ours),
      want =
        (case key do
           "w" <> writes ->
             for write <- String.split(writes, ";", trim: true),
                 do: write |> numbers.(",") |> List.to_tuple()

           "x" ->
             nil
         end),
      (ours && Enum.sort(ours)) != (want && Enum.sort(want)),
      do: {input, want, ours}

placed = report.("physics/placement.json", rows, wrong)

IO.puts(
  "PASS: under a pack's tags #{support} updates in play, #{decoration} survivals and #{updates} " <>
    "shape updates of decoration and #{placed} placements as vanilla has them"
)
