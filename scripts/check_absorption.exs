alias Valimc.Living.{Attributes, Effects, Health}
alias Valimc.Data.EffectTypes
[path] = System.argv()
data = path |> File.read!() |> JSON.decode!()
id = EffectTypes.id("absorption")
rungs = fn rows -> Enum.map(rows, fn [ticks, amp] -> {ticks, amp, false, true, true} end) end
state = fn row -> %{id => rungs.(row["rungs"])} end

assert = fn matches, row ->
  if not matches, do: raise("Native Absorption differs: #{inspect(row)}")
end

for row <- data["setters"] do
  {:ok, derived} =
    Attributes.absorption(%{id => [{200, row["amplifier"], false, true, true}]}, row["base"])

  {22, base, modifiers} = derived.attribute
  assert.(base == row["base"] and Enum.map(modifiers, &Tuple.to_list/1) == row["modifiers"], row)
  assert.(derived.maximum == row["set"]["maximum"], row)
  {:ok, pool} = Health.set_absorption(row["requested"], derived.maximum)
  assert.(pool == row["set"]["pool"], row)
  {:ok, started} = Health.start_absorption(pool, derived.maximum, row["amplifier"])
  assert.(started == row["started"]["pool"], row)
  {:ok, removed} = Attributes.absorption(%{}, row["base"])
  {:ok, pool} = Health.set_absorption(started, removed.maximum)
  assert.(pool == row["removed"]["pool"] and removed.maximum == row["removed"]["maximum"], row)
end

for row <- data["additions"] do
  {:ok, effects, changed} =
    Effects.add(state.(row["before"]), id, [
      {row["incoming_ticks"], row["incoming_amplifier"], false, true, true}
    ])

  {:ok, derived} = Attributes.absorption(effects)
  {:ok, clamped} = Health.set_absorption(row["before"]["pool"], derived.maximum)
  {:ok, pool} = Health.start_absorption(clamped, derived.maximum, row["incoming_amplifier"])

  assert.(
    changed == row["changed"] and effects[id] == rungs.(row["after"]["rungs"]) and
      pool == row["after"]["pool"] and derived.maximum == row["after"]["maximum"],
    row
  )
end

# As `Player.Vitals.tick_effects/1` runs them: an empty pool ends the effect before it ticks.
tick = fn row ->
  effects = state.(row["before"])
  {effects, ended} = Health.end_absorption(effects, row["before"]["pool"])
  {:ok, next, events} = Effects.tick(effects)
  assert.(ended == (row["before"]["pool"] == 0), row)
  {next, Enum.any?(events, &match?({:update, ^id, _, true}, &1))}
end

for row <- data["ticks"] do
  {next, promoted} = tick.(row)
  assert.(Map.has_key?(next, id) == row["remains"] and promoted == row["promotions"] > 0, row)
  if row["remains"], do: assert.(elem(hd(next[id]), 0) == row["next_ticks"], row)
end

for row <- data["promotions"] do
  {next, promoted} = tick.(row)
  {:ok, derived} = Attributes.absorption(next)
  {:ok, pool} = Health.set_absorption(row["before"]["pool"], derived.maximum)
  # Vanilla leaves an ended instance as it was and its entity removes it.
  after_tick = if row["remains"], do: row["after"], else: %{"rungs" => [], "maximum" => 0.0}

  assert.(
    promoted == row["remains"] and Map.get(next, id, []) == rungs.(after_tick["rungs"]) and
      pool == row["after"]["pool"] and derived.maximum == after_tick["maximum"],
    row
  )
end

for row <- data["removals"] do
  {:ok, derived} = Attributes.absorption(%{}, row["base"])
  {:ok, pool} = Health.set_absorption(row["before"]["pool"], derived.maximum)

  assert.(
    row["removed"] and row["after"]["rungs"] == [] and pool == row["after"]["pool"] and
      derived.maximum == row["after"]["maximum"],
    row
  )
end

IO.puts(
  "PASS: #{length(data["setters"])} native Absorption setter/start/removal contexts, #{length(data["additions"])} refreshes, #{length(data["ticks"])} instance ticks, #{length(data["promotions"])} promotions and #{length(data["removals"])} actual removals; live damage/owner excluded."
)
