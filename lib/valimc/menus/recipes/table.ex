defmodule Valimc.Menus.Recipes.Table do
  @moduledoc """
  A set of recipes ready for use (VMC-033i): `build/1` turns parsed recipes
  into one immutable term that every menu reads (`Valimc.Menus.Recipes`).

  - `recipes`: a tuple of them in vanilla's order, without their displays, and
    `numbers`, the place of each in it by its name.
  - `crafting`: which crafting recipes are worth a look at a grid, by how many
    of its cells are filled and the item of the first of those, in their order;
    `repairs` are those for any two of one item.
  - `cooking`: by type (`:smelting`, `:blasting`, `:smoking`, `:campfire`), the
    recipe of each item that has one.
  - `smithing`: the smithing recipes in order.
  - `stonecutting`: by item, the recipes a stonecutter shows for it.
  - `brewing`: by the items of a bottle and a reagent, the recipes to try.
  - `inputs`: by property set, the items its work block takes
    (`RecipePropertySet`), and `update`, those and the stonecutter's recipes as
    a client gets them (`ClientboundUpdateRecipesPacket`).
  - `displays`: a tuple of `{name, display, rest}` by the number the client
    knows it by, `rest` being what follows the display in the book's entry.
  - `book`: by name, `{numbers, notification}` of each recipe a player can know.
  """
  alias Valimc.Menus.Recipes.Rules
  alias Valimc.Protocol.Wire

  @cooking [:smelting, :blasting, :smoking, :campfire]

  @doc "The table of `recipes` (`Valimc.Menus.Recipes.Parser`), in any order."
  def build(recipes) do
    # The order vanilla registers them in: by path, then by namespace.
    recipes = Enum.sort_by(recipes, &order(&1.name))
    {displays, book} = book(recipes)

    numbered = Enum.with_index(recipes)

    plain = Enum.map(recipes, &Map.drop(&1, [:displays, :option]))
    inputs = inputs(recipes)

    %{
      recipes: List.to_tuple(plain),
      cooking: Map.new(@cooking, &{&1, cooking(plain, &1)}),
      smithing: Enum.filter(plain, &(&1.type == :smithing)),
      stonecutting: stonecutting(plain),
      brewing: brewing(plain),
      inputs: inputs,
      update: update(inputs, recipes),
      numbers: Map.new(numbered, fn {recipe, number} -> {recipe.name, number} end),
      crafting: index(numbered),
      repairs: for({%{kind: :repair_item}, number} <- numbered, do: number),
      displays: List.to_tuple(displays),
      book: book
    }
  end

  @doc "The recipe `name` of `table`, or nil."
  def get(%{numbers: numbers, recipes: recipes}, name) do
    case numbers do
      %{^name => number} -> elem(recipes, number)
      _ -> nil
    end
  end

  @doc "The first crafting recipe of `table` that takes `input` (`Rules.input/1`), or nil."
  def crafting(table, %{present: [%{item_id: item} | rest] = present} = input) do
    numbers = Map.get(table.crafting, {length(present), item}, [])

    numbers =
      case rest do
        [%{item_id: ^item}] when table.repairs != [] -> Enum.sort(table.repairs ++ numbers)
        _ -> numbers
      end

    Enum.find_value(numbers, fn number ->
      recipe = elem(table.recipes, number)
      if Rules.matches?(recipe, input), do: recipe
    end)
  end

  defp index(numbered) do
    for {%{type: :crafting} = recipe, number} <- Enum.reverse(numbered),
        {counts, items} <- openings(recipe),
        count <- counts,
        item <- items,
        reduce: %{},
        do: (index -> Map.update(index, {count, item}, [number], &[number | &1]))
  end

  # How many cells a recipe fills, and the items the first of them can hold.
  defp openings(%{kind: :shaped} = recipe) do
    filled = Enum.reject(recipe.cells, &is_nil/1)
    rows = Enum.chunk_every(recipe.cells, recipe.width)
    first = fn cells -> Enum.find(cells, & &1) end
    mirrored = rows |> Enum.flat_map(&Enum.reverse/1) |> first.()
    [{[length(filled)], items([first.(recipe.cells), mirrored])}]
  end

  defp openings(%{kind: :shapeless, ingredients: ingredients}),
    do: [{[length(ingredients)], items(ingredients)}]

  defp openings(%{kind: :dye} = recipe), do: [{2..9, items([recipe.target, recipe.dye])}]
  defp openings(%{kind: :imbue} = recipe), do: [{[9], items([recipe.material])}]

  defp openings(%{kind: :transmute, counts: least..most//_} = recipe),
    do: [{(least + 1)..(most + 1), items([recipe.input, recipe.material])}]

  defp openings(%{kind: :decorated_pot} = recipe), do: [{[4], items([recipe.back])}]

  defp openings(%{kind: :firework_rocket} = recipe),
    do: [{2..9, items([recipe.shell, recipe.fuel, recipe.star])}]

  defp openings(%{kind: :firework_star} = recipe) do
    shapes = Enum.map(recipe.shapes, &elem(&1, 1))
    [{2..9, items([recipe.trail, recipe.twinkle, recipe.fuel, recipe.dye | shapes])}]
  end

  defp openings(%{kind: :firework_star_fade} = recipe),
    do: [{2..9, items([recipe.target, recipe.dye])}]

  defp openings(%{kind: :book_cloning} = recipe),
    do: [{2..9, items([recipe.source, recipe.material])}]

  defp openings(%{kind: :map_extending} = recipe), do: [{[9], items([recipe.material])}]
  defp openings(%{kind: :banner_duplicate} = recipe), do: [{[2], items([recipe.banner])}]

  defp openings(%{kind: :shield_decoration} = recipe),
    do: [{[2], items([recipe.banner, recipe.target])}]

  # Any two of one item: `repairs`.
  defp openings(%{kind: :repair_item}), do: []

  defp items(ingredients),
    do: ingredients |> Enum.reduce(MapSet.new(), &MapSet.union(&1.items, &2)) |> MapSet.to_list()

  # What each work block takes: the ingredients of its recipes at one place.
  @inputs %{
    "smithing_template" => {:smithing, :template},
    "smithing_base" => {:smithing, :base},
    "smithing_addition" => {:smithing, :addition},
    "furnace_input" => {:smelting, :input},
    "blast_furnace_input" => {:blasting, :input},
    "smoker_input" => {:smoking, :input},
    "campfire_input" => {:campfire, :input},
    "brewing_input" => {:brewing, :input},
    "brewing_reagent" => {:brewing, :reagent}
  }

  # A recipe that nothing can be placed for counts for none of them.
  defp usable?(recipe), do: recipe.special or recipe.placement != nil

  defp inputs(recipes) do
    Map.new(@inputs, fn {set, {type, place}} ->
      taken =
        for %{type: ^type} = recipe <- recipes,
            usable?(recipe),
            ingredient = Map.fetch!(recipe, place),
            do: ingredient.items

      {set, Enum.reduce(taken, MapSet.new(), &MapSet.union/2)}
    end)
  end

  defp cooking(recipes, type) do
    for %{type: ^type} = recipe <- Enum.reverse(recipes),
        item <- recipe.input.items,
        into: %{},
        do: {item, recipe}
  end

  defp brewing(recipes) do
    for %{type: :brewing} = recipe <- Enum.reverse(recipes),
        bottle <- recipe.input.items,
        reagent <- recipe.reagent.items,
        reduce: %{},
        do: (tried -> Map.update(tried, {bottle, reagent}, [recipe], &[recipe | &1]))
  end

  defp stonecutting(recipes) do
    for %{type: :stonecutting} = recipe <- Enum.reverse(recipes),
        usable?(recipe),
        item <- recipe.input.items,
        reduce: %{},
        do: (shown -> Map.update(shown, item, [recipe], &[recipe | &1]))
  end

  defp update(inputs, recipes) do
    sets =
      for {set, items} <- Enum.sort(inputs) do
        items = Enum.sort(items)
        [Wire.string("minecraft:" <> set), counted(items, &Wire.varint/1)]
      end

    options =
      for %{type: :stonecutting} = recipe <- recipes,
          usable?(recipe),
          do: [recipe.input.wire, recipe.option]

    IO.iodata_to_binary([Wire.varint(length(sets)), sets, counted(options, & &1)])
  end

  defp counted(list, encode), do: [Wire.varint(length(list)), Enum.map(list, encode)]

  @doc "What recipe names sort by."
  def order(name) do
    [namespace, path] = :binary.split(name, ":")
    {path, namespace}
  end

  # `RecipeManager.unpackRecipeInfo`: displays and groups count up over all.
  defp book(recipes) do
    {displays, book, _groups} =
      Enum.reduce(recipes, {[], %{}, %{}}, fn
        %{special: true}, acc ->
          acc

        recipe, {displays, book, groups} ->
          {group, groups} = group(recipe.group, groups)
          rest = IO.iodata_to_binary([group, Wire.varint(recipe.category), required(recipe)])
          first = length(displays)
          rows = for display <- recipe.displays, do: {recipe.name, display, rest}
          numbers = first..(first + length(rows) - 1)//1

          {Enum.reverse(rows, displays),
           Map.put(book, recipe.name, {numbers, recipe.notification}), groups}
      end)

    {Enum.reverse(displays), book}
  end

  # An optional number: 0, or one more than it is.
  defp group("", groups), do: {<<0>>, groups}

  defp group(name, groups) do
    groups = Map.put_new(groups, name, map_size(groups))
    {Wire.varint(groups[name] + 1), groups}
  end

  defp required(recipe) do
    ingredients = if recipe.placement, do: recipe.placement.ingredients, else: []
    [1, Wire.varint(length(ingredients)), Enum.map(ingredients, & &1.wire)]
  end
end
