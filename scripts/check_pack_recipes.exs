# Recipes of data packs (`Valimc.Commands.Datapacks.recipes/1`, VMC-008a) against
# vanilla's with the same packs: which there are and which are refused, what a
# client is sent of them, and what random inputs of every work block make.
#
#   mix run --no-start scripts/check_pack_recipes.exs PACKS.json
alias Valimc.Blocks.{Brewing, Campfire, Cooking, CookingRecipes}
alias Valimc.Commands.Datapacks
alias Valimc.Data.Tags
alias Valimc.Menus.{Crafting, Recipes, Smithing}
alias Valimc.Player.RecipeBook
alias Valimc.Protocol.{Data, ItemStack}
alias Valimc.Storage.{DataPack, PackTags}

defmodule Maps do
  @moduledoc "Vanilla's side has maps 0 to 9."
  @behaviour Valimc.Menus.MapItems
  def header(id) when id < 10, do: %{scale: rem(id, 5)}
  def header(_id), do: nil
  def scale(id), do: if(id < 10, do: 1000)
  def lock(_id), do: nil
end

Valimc.Menus.MapItems.install!(Maps)
:ok = Application.ensure_loaded(:valimc)
Logger.configure(level: :none)
[path] = System.argv()

stack = fn
  "" ->
    nil

  hex ->
    {:ok, stack} = hex |> Base.decode16!(case: :lower) |> ItemStack.decode()
    stack
end

key = fn stack -> stack && {stack.count, ItemStack.identity_key(stack)} end
# What vanilla found: a recipe that makes nothing is none, for whoever crafts.
made = fn
  [] -> nil
  [_name, "" | _] -> nil
  [name, result | rest] -> {name, key.(stack.(result)), rest}
end

furnaces = for name <- ~w(furnace blast_furnace smoker), do: Data.item_block(Data.item(name))
hex = fn {_id, body} -> body |> IO.iodata_to_binary() |> Base.encode16(case: :lower) end
bits = fn float -> <<float::float-32>> |> :binary.decode_unsigned() end

signed = fn bits ->
  <<value::signed-32>> = <<bits::32>>
  value
end

# A furnace as `CookingTickOracle.observe` writes it; no slot is an empty stack.
cooking = fn row ->
  %Cooking{
    slots: row["slots"] |> Enum.map(&if(&1 != "00", do: stack.(&1))) |> List.to_tuple(),
    burn_left: row["litTimeRemaining"],
    burn_total: row["litTotalTime"],
    progress: row["cookingTimer"],
    total: row["cookingTotalTime"],
    speed: row["speed"]
  }
end

ours = %{
  "craft" => fn cells ->
    case Crafting.recipe(cells) do
      {:ok, name, result} -> [{name, key.(result), []}]
      :none -> [nil]
    end
  end,
  "cook" => fn input ->
    burning =
      for furnace <- furnaces do
        case CookingRecipes.find(input, furnace) do
          {:ok, %{result: nil}} -> nil
          {:ok, r} -> {r.key, key.(r.result), [r.base_ticks, signed.(bits.(r.experience))]}
          :none -> nil
        end
      end

    campfire =
      case Recipes.cooking(:campfire, input.item_id) do
        %{result: %{} = result} = r ->
          {^result, time} = Campfire.recipe(input)
          {r.name, key.(result), [time, signed.(bits.(r.experience))]}

        _ ->
          nil
      end

    burning ++ [campfire]
  end,
  "burn" => fn furnace ->
    {:ok, next, %{lit: lit, completed: completed}} =
      Cooking.step(cooking.(furnace), furnace["state"])

    used = if completed, do: %{completed => 1}, else: %{}
    [{next, lit, Map.merge(furnace["recipes"], used, fn _, a, b -> a + b end)}]
  end,
  "smith" => fn [template, base, addition] ->
    case Smithing.result(template, base, addition) do
      nil -> [nil]
      result -> [{Smithing.name(template, base, addition), key.(result), []}]
    end
  end,
  "cut" => fn input ->
    [Enum.map(Recipes.stonecutting(input.item_id), &{&1.name, key.(&1.result)})]
  end,
  "brew" => fn [bottle, reagent] ->
    [with(%{} = result <- Brewing.brew(bottle, reagent), do: key.(result))]
  end
}

# What a case says vanilla makes, in the same form.
theirs = fn
  "cut", [shown] ->
    [for([name, result] <- Enum.chunk_every(shown, 2), do: {name, key.(stack.(result))})]

  "burn", [furnace] ->
    [{cooking.(furnace), furnace["lit"], furnace["recipes"]}]

  "brew", [found] ->
    [with({_, result, _} <- made.(found), do: result)]

  _, found ->
    Enum.map(found, made)
end

read = fn
  %{} = furnace -> furnace
  cells when is_list(cells) -> Enum.map(cells, stack)
  one -> stack.(one)
end

base = Path.join(System.tmp_dir!(), "valimc-pack-recipes-#{System.unique_integer([:positive])}")
System.at_exit(fn _ -> File.rm_rf(base) end)
vanilla = %DataPack{id: "vanilla", name: "vanilla"}

counts =
  for {world, number} <- path |> File.read!() |> JSON.decode!() |> Enum.with_index() do
    fail = fn what -> raise("world #{number}: #{what}") end
    base = Path.join(base, "#{number}")

    for {files, pack} <- Enum.with_index(world["packs"]), {name, text} <- files do
      file = Path.join([base, "datapacks", "#{pack}", name])
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, text)
    end

    packs = [vanilla | DataPack.discover(base)]
    Tags.publish(Tags.prepare(PackTags.load(packs)))
    {recipes, bad} = Datapacks.recipes(packs)
    Recipes.use_table(recipes)
    refused = for {name, _reason} <- bad, do: name

    if refused != world["refused"] do
      reasons = Enum.filter(bad, &(elem(&1, 0) not in world["refused"]))
      taken = world["refused"] -- refused

      texts =
        for "t:" <> name <- taken,
            files <- world["packs"],
            text = files["data/t/recipe/#{name}.json"],
            do: text

      fail.(
        "refused wrongly #{inspect(reasons, limit: 8)}, taken wrongly #{Enum.join(texts, "\n")}"
      )
    end

    names = Recipes.table().recipes |> Tuple.to_list() |> Enum.map(& &1.name)

    if names != world["names"],
      do: fail.("other recipes: #{inspect({names -- world["names"], world["names"] -- names})}")

    if update = world["update"] do
      if hex.(Recipes.packet()) != update, do: fail.("the work blocks' recipes differ")

      if hex.(RecipeBook.learned(RecipeBook.names())) != world["book"],
        do: fail.("the book differs")
    end

    for {kind, cases} <- world["cases"], reduce: %{} do
      counts ->
        for [input | found] <- cases do
          input = read.(input)
          expected = theirs.(kind, found)
          actual = ours[kind].(input)

          if actual != expected,
            do:
              fail.(
                "#{kind} of #{inspect(input, limit: :infinity)}: #{inspect(actual)}, vanilla #{inspect(expected)}"
              )
        end

        Map.put(counts, kind, length(cases))
    end
  end

# Without packs the recipes are vanilla's own again.
Tags.publish(Tags.prepare(PackTags.load([vanilla])))
{recipes, []} = Datapacks.recipes([vanilla])
Recipes.use_table(recipes)
true = Recipes.table() == Recipes.vanilla()
File.rm_rf!(base)

total = Enum.reduce(counts, %{}, &Map.merge(&1, &2, fn _, a, b -> a + b end))

IO.puts(
  "PASS: #{length(counts)} worlds with two packs of recipes, and #{inspect(total)} inputs of their work blocks"
)
