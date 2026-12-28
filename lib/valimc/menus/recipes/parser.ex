defmodule Valimc.Menus.Recipes.Parser do
  @moduledoc """
  A recipe from its data form (`Recipe.DIRECT_CODEC`), vanilla's or a data
  pack's (VMC-033i): `parse/2` gives a map or the reason it cannot be used.

  Every recipe has its `name`, its serializer as `kind`, the `type` that says
  where it is used, whether it is `special` (never in a book), its `group`,
  `category` and `notification` in the book, its `placement` (the ingredients
  and the cells they go to, nil for one that cannot be placed) and its
  `displays` in network form. The rest is the kind's own.

  An ingredient is `%{items: MapSet, order: [id], wire: binary}`: the items it
  takes, also in the order it names them, and its network form, which names a tag
  by its name.
  """
  alias Valimc.Data.{Float32, PotionTypes}
  alias Valimc.Living.Durability
  alias Valimc.Menus.Recipes.Display
  alias Valimc.Protocol.{Data, ItemData, ItemPredicate, ItemStack, ItemTypes, Wire}
  alias Valimc.Text
  alias Valimc.Text.Identifier

  # `RecipeBookCategories`, in the order of their registry.
  @categories ~w(crafting_building_blocks crafting_redstone crafting_equipment crafting_misc
                 furnace_food furnace_blocks furnace_misc blast_furnace_blocks blast_furnace_misc
                 smoker_food stonecutter smithing campfire)
              |> Enum.with_index()
              |> Map.new()
  @crafting %{
    "building" => @categories["crafting_building_blocks"],
    "redstone" => @categories["crafting_redstone"],
    "equipment" => @categories["crafting_equipment"],
    "misc" => @categories["crafting_misc"]
  }
  # A cooking recipe's category by its own word, and where it cooks.
  @cooking %{
    "smelting" =>
      {:smelting, "furnace",
       %{
         "food" => @categories["furnace_food"],
         "blocks" => @categories["furnace_blocks"],
         "misc" => @categories["furnace_misc"]
       }},
    "blasting" =>
      {:blasting, "blast_furnace",
       %{
         "food" => @categories["blast_furnace_misc"],
         "blocks" => @categories["blast_furnace_blocks"],
         "misc" => @categories["blast_furnace_misc"]
       }},
    "smoking" =>
      {:smoking, "smoker", Map.new(~w(food blocks misc), &{&1, @categories["smoker_food"]})},
    "campfire_cooking" =>
      {:campfire, "campfire", Map.new(~w(food blocks misc), &{&1, @categories["campfire"]})}
  }
  @cooking_kinds Map.keys(@cooking)
  # `FireworkExplosion.Shape`.
  @shapes ~w(small_ball large_ball star creeper burst)

  @doc """
  The recipe `name` of the decoded JSON `form`: `{:ok, recipe}` or `{:error,
  reason}`. `tags` are the item tags its ingredients may name, vanilla's or those
  the world's packs make of them (`%{tag => ids}`).
  """
  def parse(name, form, tags \\ Data.tags()["minecraft:item"])

  def parse(name, %{"type" => type} = form, tags) when is_binary(type) do
    # What a form says is under names, so that this key is ours.
    {:ok, type |> plain() |> read(Map.put(form, :tags, tags)) |> complete(name)}
  catch
    {:recipe_error, reason} -> {:error, reason}
  end

  def parse(_name, _form, _tags), do: {:error, "it has no type"}

  defp plain("minecraft:" <> type), do: type
  defp plain(type), do: type

  defp complete(recipe, name) do
    Map.merge(
      %{name: name, special: false, group: "", category: @categories["crafting_misc"]},
      recipe
    )
    |> Map.put_new(:notification, false)
    |> Map.put_new(:placement, nil)
    |> Map.put_new(:displays, [])
  end

  # ## The kinds a player can learn

  defp read("crafting_shaped", form) do
    {width, height, cells} = pattern(form)
    result = template(form, "result")

    form
    |> crafting(:shaped)
    |> Map.merge(%{width: width, height: height, cells: cells, result: stack(result)})
    |> Map.merge(%{
      placement: placement(cells),
      displays: [
        Display.shaped(width, height, Enum.map(cells, &shown/1), Display.stack(result))
      ]
    })
  end

  defp read("crafting_shapeless", form) do
    ingredients = ingredients(form, "ingredients")
    result = template(form, "result")

    form
    |> crafting(:shapeless)
    |> Map.merge(%{ingredients: ingredients, result: stack(result)})
    |> Map.merge(%{
      placement: placement(ingredients),
      displays: [Display.shapeless(Enum.map(ingredients, &shown/1), Display.stack(result))]
    })
  end

  defp read("crafting_dye", form) do
    [target, dye] = for key <- ~w(target dye), do: ingredient(form, key)
    dyes = Display.only_with(shown(dye), "minecraft:dye")

    form
    |> crafting(:dye)
    |> Map.merge(%{target: target, dye: dye, result: template(form, "result")})
    |> Map.merge(%{
      placement: placement([target, dye]),
      displays: [
        Display.shapeless([shown(target), dyes], Display.dyed(dyes, shown(target)))
      ]
    })
  end

  defp read("crafting_imbue", form) do
    [source, material] = for key <- ~w(source material), do: ingredient(form, key)
    result = template(form, "result")
    ring = fn middle, edge -> List.duplicate(edge, 4) ++ [middle] ++ List.duplicate(edge, 4) end
    around = ring.(Display.any_potion(shown(source)), shown(material))

    form
    |> crafting(:imbue)
    |> Map.merge(%{source: source, material: material, result: stack(result)})
    |> Map.merge(%{
      placement: placement(ring.(source, material)),
      displays: [Display.shaped(3, 3, around, Display.any_potion(Display.stack(result)))]
    })
  end

  defp read("crafting_transmute", form) do
    [input, material] = for key <- ~w(input material), do: ingredient(form, key)
    {least, most} = bounds(form, "material_count", {1, 1}, 1..8)
    result = transmuted(form["result"])
    add = boolean(form, "add_material_count_to_result", false)

    # Vanilla's displays count their material up from one, whatever the least is.
    displays =
      for {count, shown} <- Enum.with_index(least..most, 1) do
        size = if add, do: result.count + count, else: result.count
        inputs = [shown(input) | List.duplicate(shown(material), shown)]
        Display.shapeless(inputs, transmuted_display(result, input, size))
      end

    form
    |> crafting(:transmute)
    |> Map.merge(%{input: input, material: material, counts: least..most})
    |> Map.merge(%{result: result, add: add})
    |> Map.merge(%{
      placement: placement([input | List.duplicate(material, most)]),
      displays: displays
    })
  end

  defp read(kind, form) when kind in @cooking_kinds do
    {type, station, categories} = Map.fetch!(@cooking, kind)
    input = ingredient(form, "ingredient")
    result = template(form, "result")
    experience = number(form, "experience", 0.0)
    time = integer(form, "cookingtime")

    %{
      kind: :cooking,
      type: type,
      group: string(form, "group", ""),
      category: word(form, "category", "misc", categories),
      notification: boolean(form, "show_notification", true),
      input: input,
      result: stack(result),
      experience: experience,
      time: time,
      placement: placement([input]),
      displays: [
        Display.furnace(shown(input), Display.stack(result), station, time, experience)
      ]
    }
  end

  defp read("stonecutting", form) do
    input = ingredient(form, "ingredient")
    result = template(form, "result")

    %{
      kind: :stonecutting,
      type: :stonecutting,
      category: @categories["stonecutter"],
      notification: boolean(form, "show_notification", true),
      input: input,
      result: stack(result),
      option: Display.stack(result),
      placement: placement([input]),
      displays: [Display.stonecutter(shown(input), Display.stack(result))]
    }
  end

  # No book shows what a stand brews.
  defp read("brewing", form) do
    %{
      kind: :brewing,
      type: :brewing,
      special: true,
      input: potion_ingredient(form, "input"),
      reagent: potion_ingredient(form, "reagent"),
      result: form |> template("output") |> stack()
    }
  end

  defp read("smithing_transform", form) do
    result = template(form, "result")

    form
    |> smithing(:smithing_transform, fn _template, _base, _addition -> Display.stack(result) end)
    |> Map.put(:result, result)
  end

  defp read("smithing_trim", form) do
    for key <- ~w(template addition), form[key] == nil, do: refuse("no #{key}")
    pattern = identifier(form["pattern"], "pattern")
    id = Data.find_registry_id("minecraft:trim_pattern", pattern)
    if id == nil, do: refuse("no trim pattern #{pattern}")

    form
    |> smithing(:smithing_trim, fn _template, base, addition ->
      Display.trim(base, addition, id)
    end)
    |> Map.put(:pattern, pattern)
  end

  # ## The kinds that read their ingredients: no book has them (VMC-033j)

  defp read("crafting_decorated_pot", form),
    do: special(form, :decorated_pot, ~w(back left right front)a)

  defp read("crafting_special_bannerduplicate", form),
    do: special(form, :banner_duplicate, [:banner])

  defp read("crafting_special_bookcloning", form) do
    {least, most} = bounds(form, "allowed_generations", {0, 1}, 0..2)

    form
    |> special(:book_cloning, [:source, :material])
    |> Map.put(:generations, least..most)
  end

  defp read("crafting_special_firework_rocket", form),
    do: special(form, :firework_rocket, [:shell, :fuel, :star])

  defp read("crafting_special_firework_star", form) do
    shapes =
      case form["shapes"] do
        {:in_order, shapes} -> shapes
        %{} = shapes -> Map.to_list(shapes)
        _ -> refuse("no shapes")
      end

    shapes =
      for {shape, items} <- shapes do
        unless shape in @shapes, do: refuse("no firework shape #{shape}")
        {shape, taken(items, form.tags)}
      end

    form
    |> special(:firework_star, [:trail, :twinkle, :fuel, :dye])
    |> Map.update!(:result, &stack/1)
    |> Map.put(:shapes, shapes)
  end

  defp read("crafting_special_firework_star_fade", form),
    do: special(form, :firework_star_fade, [:target, :dye])

  defp read("crafting_special_mapextending", form),
    do: special(form, :map_extending, [:map, :material], transmuted(form["result"]))

  defp read("crafting_special_repairitem", _form),
    do: %{kind: :repair_item, type: :crafting, special: true}

  defp read("crafting_special_shielddecoration", form),
    do: special(form, :shield_decoration, [:banner, :target])

  defp read(type, _form), do: refuse("no recipe type #{type}")

  defp special(form, kind, ingredients, result \\ nil) do
    ingredients
    |> Map.new(&{&1, ingredient(form, Atom.to_string(&1))})
    |> Map.merge(%{
      kind: kind,
      type: :crafting,
      special: true,
      result: result || template(form, "result")
    })
  end

  defp crafting(form, kind) do
    %{
      kind: kind,
      type: :crafting,
      group: string(form, "group", ""),
      category: word(form, "category", "misc", @crafting),
      notification: boolean(form, "show_notification", true)
    }
  end

  defp smithing(form, kind, result) do
    [template, addition] =
      for key <- ~w(template addition), do: if(form[key] != nil, do: ingredient(form, key))

    base = ingredient(form, "base")
    [first, second, third] = Enum.map([template, base, addition], &shown/1)

    %{
      kind: kind,
      type: :smithing,
      category: @categories["smithing"],
      notification: boolean(form, "show_notification", true),
      template: template,
      base: base,
      addition: addition,
      placement: placement([template, base, addition]),
      displays: [Display.smithing(first, second, third, result.(first, second, third))]
    }
  end

  # `PlacementInfo`: the ingredients, and for each cell the one it takes. One
  # whose tag is empty cannot be placed.
  defp placement(cells) do
    ingredients = Enum.reject(cells, &is_nil/1)

    unless ingredients == [] or Enum.any?(ingredients, &(MapSet.size(&1.items) == 0)) do
      {slots, _} =
        Enum.map_reduce(cells, 0, fn
          nil, index -> {nil, index}
          _, index -> {index, index + 1}
        end)

      %{ingredients: ingredients, slots: slots}
    end
  end

  # `ShapedRecipePattern`: the pattern without its empty edges.
  defp pattern(form) do
    rows = form["pattern"]
    keys = form["key"]

    unless is_list(rows) and length(rows) in 1..3 and
             Enum.all?(rows, &(is_binary(&1) and Wire.utf16_length(&1) <= 3)) and
             length(Enum.uniq_by(rows, &Wire.utf16_length/1)) == 1,
           do: refuse("a pattern has one to three rows of one width up to 3")

    unless is_map(keys) and
             Enum.all?(Map.keys(keys), &(Wire.utf16_length(&1) == 1 and &1 != " ")),
           do: refuse("a key is one character and no space")

    keys = Map.new(keys, fn {symbol, given} -> {symbol, taken(given, form.tags)} end)

    cells =
      for {row, y} <- Enum.with_index(rows),
          {symbol, x} <- row |> String.codepoints() |> Enum.with_index(),
          symbol != " ",
          into: %{},
          do: {{x, y}, symbol}

    if cells == %{}, do: refuse("the pattern is empty")
    used = MapSet.new(Map.values(cells))

    for symbol <- used, not is_map_key(keys, symbol), do: refuse("no key for '#{symbol}'")
    for {symbol, _} <- keys, symbol not in used, do: refuse("the key '#{symbol}' is not used")

    {left, right} = cells |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.min_max()
    {top, bottom} = cells |> Map.keys() |> Enum.map(&elem(&1, 1)) |> Enum.min_max()

    {right - left + 1, bottom - top + 1,
     for(y <- top..bottom, x <- left..right, do: keys[cells[{x, y}]])}
  end

  # ## Values

  defp ingredients(form, key) do
    case form[key] do
      list when is_list(list) and length(list) in 1..9 -> Enum.map(list, &taken(&1, form.tags))
      _ -> refuse("#{key} is not a list of one to nine ingredients")
    end
  end

  defp ingredient(form, key) do
    if form[key] == nil, do: refuse("no #{key}")
    taken(form[key], form.tags)
  end

  # `PotionIngredient`: an ingredient, and the potions it asks for by number, or
  # `:any` for one of a potion's items whatever it holds; with what it asks of the
  # effects, both and a test of `Valimc.Protocol.ItemPredicate`.
  defp potion_ingredient(form, key) do
    case form[key] do
      %{"item" => item} = given ->
        item |> taken(form.tags) |> Map.put(:potions, potions(given["potion_contents"]))

      _ ->
        refuse("no #{key} with an item")
    end
  end

  defp potions(nil), do: nil

  # The effects a potion has beside, as a test of its contents.
  defp potions(%{"effects" => _} = given) do
    {effects, given} = Map.split(given, ["effects"])
    tag = Text.from_json(%{"minecraft:potion_contents" => effects})

    case ItemPredicate.catching(fn -> ItemPredicate.partial!(tag) end) do
      {:ok, tests} -> {potions(given), tests}
      {:error, reason} -> refuse(reason)
    end
  end

  defp potions(%{"potions" => "#" <> tag}) do
    tag = identifier(tag, "tag")
    MapSet.new(Data.tags()["minecraft:potion"][tag] || refuse("no potion tag #{tag}"))
  end

  defp potions(%{"potions" => name} = given) when is_binary(name),
    do: potions(%{given | "potions" => [name]})

  defp potions(%{"potions" => names}) when is_list(names) do
    MapSet.new(names, fn name ->
      name = identifier(name, "potion")
      PotionTypes.find(name) || refuse("no potion #{name}")
    end)
  end

  defp potions(%{}), do: :any
  defp potions(_), do: refuse("bad potion contents")

  # An ingredient's data form: an item, a list of them or a tag.
  defp taken("#" <> tag, tags) do
    tag = identifier(tag, "tag")

    case tags[tag] do
      nil ->
        refuse("no item tag #{tag}")

      ids ->
        ingredient_of(ids, [0, Wire.string(tag)])
    end
  end

  defp taken(name, tags) when is_binary(name), do: taken([name], tags)
  defp taken([_ | _] = names, _tags), do: names |> Enum.map(&item/1) |> listed()

  defp taken(_given, _tags), do: refuse("an ingredient is an item, a list of items or a tag")

  defp listed(ids),
    do: ingredient_of(ids, [Wire.varint(length(ids) + 1), Enum.map(ids, &Wire.varint/1)])

  defp ingredient_of(ids, wire),
    do: %{items: MapSet.new(ids), order: ids, wire: IO.iodata_to_binary(wire)}

  defp shown(nil), do: Display.empty()
  defp shown(ingredient), do: Display.ingredient(ingredient)

  defp item(name) do
    name = identifier(name, "item")

    if ItemTypes.known?(name) and name != "minecraft:air",
      do: ItemTypes.id(name),
      else: refuse("no item #{name}")
  end

  defp identifier(name, what) do
    with true <- is_binary(name), {:ok, id} <- Identifier.parse(name) do
      id
    else
      _ -> refuse("bad #{what} #{inspect(name)}")
    end
  end

  # An `ItemStackTemplate`: what a recipe makes, before it is one.
  defp template(form, key) do
    if form[key] == nil, do: refuse("no #{key}")
    form[key] |> Text.from_json() |> ItemData.template()
  catch
    {:component_error, reason} -> refuse("bad #{key}: #{reason}")
  end

  @doc "`ItemStackTemplate.create`: the stack of a template, nil for one no stack can be
  or that is worn through."
  def stack(template) do
    stack = ItemStack.normalize(template)
    if not Durability.broken?(stack), do: stack
  catch
    _ -> nil
  end

  # `TransmuteResult`: a template whose item may be the input's.
  defp transmuted(name) when is_binary(name), do: transmuted(%{"id" => name})

  defp transmuted(%{} = form) do
    # Any item stands in for one that is not named.
    named = form["id"] != nil
    template = template(%{"result" => Map.put_new(form, "id", "minecraft:stone")}, "result")
    if named, do: template, else: %{template | item_id: nil}
  end

  defp transmuted(_), do: refuse("no result")

  defp transmuted_display(%{item_id: nil} = result, input, size) do
    input.order
    |> Enum.map(&Display.stack(%{result | item_id: &1, count: size}))
    |> Display.composite()
  end

  defp transmuted_display(result, _input, size), do: Display.stack(%{result | count: size})

  defp string(form, key, default) do
    case Map.get(form, key, default) do
      text when is_binary(text) -> text
      _ -> refuse("#{key} is not a text")
    end
  end

  defp boolean(form, key, default) do
    case Map.get(form, key, default) do
      value when is_boolean(value) -> value
      _ -> refuse("#{key} is not true or false")
    end
  end

  defp number(form, key, default) do
    case Map.get(form, key, default) do
      value when is_number(value) and abs(value) <= 3.4028234e38 -> Float32.round(value / 1)
      _ -> refuse("#{key} is not a number")
    end
  end

  # `Number.intValue` of a number in JSON: its lowest 32 bits.
  defp integer(form, key) do
    case form[key] do
      value when is_number(value) ->
        <<whole::signed-32>> = <<trunc(value)::32>>
        whole

      _ ->
        refuse("#{key} is not a number")
    end
  end

  defp word(form, key, default, words) do
    value = Map.get(form, key, default)
    Map.get(words, value) || refuse("no #{key} #{inspect(value)}")
  end

  # `MinMaxBounds.Ints` within `allowed`.
  defp bounds(form, key, default, allowed) do
    {least, most} =
      case form[key] do
        nil -> default
        exactly when is_integer(exactly) -> {exactly, exactly}
        %{} = range -> {range["min"], range["max"]}
        _ -> refuse("bad #{key}")
      end

    if is_integer(least) and is_integer(most) and least <= most and least in allowed and
         most in allowed,
       do: {least, most},
       else: refuse("#{key} must lie within #{allowed.first} and #{allowed.last}")
  end

  defp refuse(reason), do: throw({:recipe_error, reason})
end
