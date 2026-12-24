# What each living type registers for its AI against vanilla's (VMC-043n,
# `MobListOracle`): goals and targets with priorities and flags, a brain's
# activities with what they ask, what they erase and their behaviours in
# order. What is missing here has its reason in `@missing`, and a reason
# whose gap is closed fails too.
defmodule Valimc.Check.MobList do
  # `{type, place, name} => reason`; place `:type` for a whole family.
  @farming "farming villagers (VMC-043n2)"
  @village "walking through a village at night (VMC-043n3)"
  @missing %{
    {"minecraft:blaze", :goals, "MoveTowardsRestrictionGoal"} =>
      "it never runs: nothing gives a blaze a home",
    {"minecraft:dolphin", :goals, "FollowPlayerRiddenEntityGoal"} =>
      "dolphins after a ridden boat (VMC-043n3)",
    {"minecraft:hoglin", "fight", "AnimalMakeLove"} => "breeding hoglins (VMC-043n1)",
    {"minecraft:hoglin", "idle", "AnimalMakeLove"} => "breeding hoglins (VMC-043n1)",
    {"minecraft:husk", :goals, "MoveThroughVillageGoal"} => @village,
    {"minecraft:illusioner", :type, "its family"} => "VMC-043n3",
    {"minecraft:piglin_brute", :type, "its family"} => "VMC-043n1",
    {"minecraft:villager", "work", "HarvestFarmland"} => @farming,
    {"minecraft:villager", "work", "UseBonemeal"} => @farming,
    {"minecraft:villager#baby", "play", "PlayTagWithOtherKids"} => "babies' tag (VMC-043n2)",
    {"minecraft:villager#farmer", "work", "HarvestFarmland"} => @farming,
    {"minecraft:villager#farmer", "work", "UseBonemeal"} => @farming,
    {"minecraft:villager#farmer", "work", "WorkAtComposter"} => @farming,
    {"minecraft:zoglin", :type, "its family"} => "VMC-043n1",
    {"minecraft:zombie", :goals, "MoveThroughVillageGoal"} => @village,
    {"minecraft:zombie_villager", :goals, "MoveThroughVillageGoal"} => @village
  }

  @flags [{"move", 1}, {"look", 2}, {"jump", 4}, {"target", 8}]

  def run(path) do
    types = path |> File.read!() |> JSON.decode!() |> Map.fetch!("types")

    found =
      for {type, %{"mob" => true} = vanilla} <- Enum.sort(types),
          difference <- differences(type, vanilla),
          do: difference

    {missing, wrong} = Enum.split_with(found, &match?({:missing, _}, &1))
    missing = MapSet.new(missing, &elem(&1, 1))
    known = @missing |> Map.keys() |> MapSet.new()
    unknown = MapSet.difference(missing, known)
    closed = MapSet.difference(known, missing)

    Enum.each(wrong, fn {:wrong, text} -> IO.puts("differs: " <> text) end)
    Enum.each(unknown, &IO.puts("missing without a reason: #{inspect(&1)}"))
    Enum.each(closed, &IO.puts("no longer missing: #{inspect(&1)}"))

    if wrong != [] or MapSet.size(unknown) + MapSet.size(closed) > 0,
      do: System.halt(1)

    mobs = Enum.count(types, fn {name, t} -> t["mob"] and not String.contains?(name, "#") end)

    IO.puts(
      "PASS: goals, targets and brains of #{mobs} mobs equal vanilla's, " <>
        "but for #{MapSet.size(missing)} named gaps."
    )
  end

  defp differences(type, vanilla) do
    case ours(type) do
      nil ->
        # A type with nothing to do needs no family (a giant).
        if vanilla["goals"] == [] and vanilla["targets"] == [] and vanilla["brain"] == nil,
          do: [],
          else: [{:missing, {type, :type, "its family"}}]

      {goals, targets, brain} ->
        goals(type, :goals, vanilla["goals"], goals) ++
          goals(type, :targets, vanilla["targets"], targets) ++
          brain(type, vanilla["brain"], brain)
    end
  end

  defp ours("minecraft:villager#baby"),
    do: Valimc.Native.mob_oracle_ai_list("minecraft:villager", [{"age", -24_000}])

  defp ours("minecraft:villager#farmer"),
    do:
      Valimc.Native.mob_oracle_ai_list("minecraft:villager", [{"profession", "minecraft:farmer"}])

  defp ours(type), do: Valimc.Native.mob_oracle_ai_list(type, [])

  defp goals(type, place, vanilla, ours) do
    theirs = for [priority, name, flags] <- vanilla, do: {priority, name, bits(flags)}
    # A skeleton trap's goal is ours at all times and vanilla's while it is one.
    ours = Enum.reject(ours, &(elem(&1, 1) == "SkeletonTrapGoal"))
    unbuilt = for {_, name, _, false} <- ours, do: {:missing, {type, place, name}}
    same(type, place, theirs, for({p, name, flags, _} <- ours, do: {p, name, flags})) ++ unbuilt
  end

  defp bits(flags), do: Enum.sum(for {name, bit} <- @flags, name in flags, do: bit)

  defp brain(_type, nil, nil), do: []
  defp brain(type, nil, _), do: [{:wrong, "#{type}: vanilla's has no brain"}]
  defp brain(type, _, nil), do: [{:missing, {type, :brain, "its brain"}}]

  defp brain(type, vanilla, {sensors, activities}) do
    ours =
      Map.new(activities, fn {name, requires, erases, behaviors} ->
        {name, {Enum.sort(requires), Enum.sort(erases), behaviors}}
      end)

    theirs =
      Map.new(vanilla["activities"], fn {name, a} ->
        {name, {a["requires"], a["erases"], for([p, b] <- a["behaviors"], do: {p, b})}}
      end)

    names = Enum.uniq(Map.keys(ours) ++ Map.keys(theirs))

    same(type, :sensors, length(vanilla["sensors"]), sensors) ++
      Enum.flat_map(names, fn name ->
        activity(type, name, Map.get(theirs, name), Map.get(ours, name))
      end)
  end

  defp activity(type, name, _, nil), do: [{:missing, {type, name, "the activity"}}]
  defp activity(type, name, nil, _), do: [{:wrong, "#{type} #{name}: not vanilla's"}]

  defp activity(type, name, {requires, erases, theirs}, {asks, forgets, ours}) do
    built = for {p, b} <- ours, do: {p, String.replace(b, "inert ", "")}

    unbuilt =
      for {_, b} <- ours,
          [_, gone] <- Regex.scan(~r/inert (\w+)/, b),
          do: {:missing, {type, name, gone}}

    same(type, name, {requires, erases}, {asks, forgets}) ++
      same(type, name, theirs, built) ++ unbuilt
  end

  defp same(_type, _place, same, same), do: []

  defp same(type, place, theirs, ours) when is_list(theirs) do
    text =
      "#{type} #{place}: only vanilla's #{inspect(theirs -- ours)}, only ours #{inspect(ours -- theirs)}"

    [{:wrong, if(theirs -- ours == [], do: "#{type} #{place}: another order", else: text)}]
  end

  defp same(type, place, theirs, ours),
    do: [{:wrong, "#{type} #{place}: vanilla's #{inspect(theirs)}, ours #{inspect(ours)}"}]
end

[path] = System.argv()
Valimc.Entity.MobFacts.install!()
Valimc.Data.BlockFacts.install!()
Valimc.Check.MobList.run(path)
