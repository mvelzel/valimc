defmodule Valimc.Menus.Recipes.Assembly do
  @moduledoc """
  What a crafting recipe makes of a grid it takes (`CraftingRecipe.assemble`)
  and what stays behind (`getRemainingItems`), by its kind (VMC-033j).
  """
  use Valimc.Data.Facts, "crafting/vanilla_recipes.json"
  alias Valimc.Data.Float32
  alias Valimc.Menus.{Anvil, Loom}
  alias Valimc.Menus.Recipes.Rules
  alias Valimc.Protocol.{Books, ItemStack, ItemTypes}

  import Rules, only: [takes?: 2]

  # The item each item leaves behind when it is crafted with.
  @remainders Map.new(@facts["remainders"], fn {item, left} ->
                {ItemTypes.id(item), %ItemStack{item_id: ItemTypes.id(left)}}
              end)
  # A dye's colour on cloth and in a firework, by its name.
  @dyes Map.new(@facts["dyes"], fn {name, [diffuse, firework]} -> {name, {diffuse, firework}} end)

  @patterns "minecraft:banner_patterns"
  @dyed "minecraft:dyed_color"
  @explosion "minecraft:firework_explosion"
  @plain_explosion %{
    "shape" => "small_ball",
    "colors" => [],
    "fade_colors" => [],
    "has_trail" => false,
    "has_twinkle" => false
  }

  @doc "`DyedItemColor.applyDyes`: one of `stack` in the colour the `dyes`, by name, mix with its own."
  def dyed(%ItemStack{} = stack, dyes) do
    colours = for dye <- dyes, do: @dyes |> Map.fetch!(dye) |> elem(0)
    now = ItemStack.component(stack, @dyed)
    set(%{stack | count: 1}, @dyed, mixed(if(now, do: [now | colours], else: colours)))
  end

  @doc "The stack `recipe` makes of `input` (`Rules.input/1`), or nil for none."
  def assemble(%{kind: kind} = recipe, _input) when kind in [:shaped, :shapeless],
    do: recipe.result

  def assemble(%{kind: :dye} = recipe, %{present: present}) do
    {[target], dyes} = Enum.split_with(present, &takes?(recipe.target, &1))
    colours = for dye <- dyes, do: dye |> colour() |> elem(0)
    now = ItemStack.component(target, @dyed)

    recipe.result
    |> Rules.applied(recipe.result.count, target)
    |> set(@dyed, mixed(if(now, do: [now | colours], else: colours)))
  end

  def assemble(%{kind: :imbue} = recipe, %{cells: cells}) do
    potion = "minecraft:potion_contents"
    set(recipe.result, potion, cells |> Enum.at(4) |> ItemStack.component(potion))
  end

  def assemble(%{kind: :transmute} = recipe, %{present: present}) do
    input = Enum.find(present, &takes?(recipe.input, &1))
    more = if recipe.add, do: length(present) - 1, else: 0
    Rules.applied(recipe.result, recipe.result.count + more, input)
  end

  def assemble(%{kind: :decorated_pot} = recipe, %{cells: cells}) do
    sides =
      for {side, cell} <- [{"back", 1}, {"left", 3}, {"right", 5}, {"front", 7}],
          into: %{},
          do: {side, ItemStack.normalize(%{Enum.at(cells, cell) | count: 1})}

    under(recipe.result, "minecraft:pot_decorations", sides)
  end

  def assemble(%{kind: :firework_rocket} = recipe, %{present: present}) do
    {fuel, others} = Enum.split_with(present, &takes?(recipe.fuel, &1))

    explosions =
      for stack <- others,
          takes?(recipe.star, stack),
          explosion = ItemStack.component(stack, @explosion),
          do: explosion

    under(recipe.result, "minecraft:fireworks", %{
      "flight_duration" => length(fuel),
      "explosions" => explosions
    })
  end

  def assemble(%{kind: :firework_star} = recipe, %{present: present}) do
    explosion =
      Enum.reduce(present, @plain_explosion, fn stack, explosion ->
        cond do
          shape = Rules.shape(recipe, stack) -> %{explosion | "shape" => shape}
          takes?(recipe.twinkle, stack) -> %{explosion | "has_twinkle" => true}
          takes?(recipe.trail, stack) -> %{explosion | "has_trail" => true}
          takes?(recipe.dye, stack) -> burning(explosion, "colors", stack)
          true -> explosion
        end
      end)

    set(recipe.result, @explosion, explosion)
  end

  def assemble(%{kind: :firework_star_fade} = recipe, %{present: present}) do
    # What is a dye by its item is one here even without a colour, and no star then.
    {dyes, others} = Enum.split_with(present, &takes?(recipe.dye, &1))

    with %ItemStack{} = target <- Enum.find(others, &takes?(recipe.target, &1)) do
      explosion = ItemStack.component(target, @explosion) || @plain_explosion

      explosion =
        Enum.reduce(dyes, %{explosion | "fade_colors" => []}, &burning(&2, "fade_colors", &1))

      recipe.result |> Rules.applied(recipe.result.count, target) |> set(@explosion, explosion)
    end
  end

  def assemble(%{kind: :book_cloning} = recipe, %{present: present}) do
    {[source], blanks} = Enum.split_with(present, &takes?(recipe.source, &1))

    with %ItemStack{} = copy <-
           Rules.applied(recipe.result, recipe.result.count + length(blanks) - 1, source) do
      content = Books.content(source)
      # `WrittenBookContent.craftCopy`: a copy of a copy, one further on.
      copied = %{content | "generation" => content["generation"] + 1}
      set(copy, "minecraft:written_book_content", copied)
    end
  end

  def assemble(%{kind: :map_extending} = recipe, %{present: present}) do
    map = Rules.map(present)

    recipe.result
    |> Rules.applied(recipe.result.count, map)
    |> set("minecraft:map_post_processing", "scale")
  end

  def assemble(%{kind: :banner_duplicate} = recipe, %{present: present}),
    do: Rules.applied(recipe.result, recipe.result.count, Enum.find(present, &patterned?/1))

  def assemble(%{kind: :shield_decoration} = recipe, %{present: present}) do
    {[banner], [target]} = Enum.split_with(present, &Rules.banner?(recipe, &1))

    recipe.result
    |> Rules.applied(recipe.result.count, target)
    |> set(@patterns, ItemStack.component(banner, @patterns))
    |> set("minecraft:base_color", Loom.banner(banner))
  end

  # `RepairItemRecipe`: a fresh item with the damage of both taken together
  # and a twentieth more life, and the curses of both.
  def assemble(%{kind: :repair_item}, %{present: [first, second]}) do
    [{most, left}, {other, other_left}] = Enum.map([first, second], &life/1)
    durability = max(most, other)
    damage = max(durability - (left + other_left + div(durability * 5, 100)), 0)

    curses = Map.merge(Anvil.curses(first), Anvil.curses(second), fn _name, a, b -> max(a, b) end)

    %ItemStack{item_id: first.item_id}
    |> set("minecraft:max_damage", durability)
    |> set("minecraft:damage", min(damage, durability))
    |> Anvil.put_levels(curses)
    |> ItemStack.normalize()
  end

  @doc "`getRemainingItems`: what crafting `recipe` leaves of each cell of `grid`, or nil."
  def left(%{kind: :book_cloning}, grid) do
    # Vanilla looks no further than the book it copied.
    {cells, _} =
      Enum.map_reduce(grid, false, fn
        stack, done when done or stack == nil ->
          {nil, done}

        stack, false ->
          cond do
            left = remainder(stack) -> {left, false}
            Books.written?(stack) -> {%{stack | count: 1}, true}
            true -> {nil, false}
          end
      end)

    cells
  end

  def left(%{kind: :banner_duplicate}, grid) do
    for stack <- grid do
      if stack,
        do: remainder(stack) || if(patterned?(stack), do: %{stack | count: 1})
    end
  end

  def left(_recipe, grid), do: Enum.map(grid, &(&1 && remainder(&1)))

  @doc "What one of `stack` leaves behind in a crafting grid, or nil."
  def remainder(%ItemStack{item_id: item}), do: @remainders[item]

  # `DyedItemColor.applyDyes`: the mean of the colours, as bright as they are
  # on average.
  defp mixed(colours) do
    count = length(colours)
    parts = for <<_::8, r, g, b>> <- Enum.map(colours, &<<&1::32>>), do: [r, g, b]
    bright = parts |> Enum.map(&Enum.max/1) |> Enum.sum()
    mean = parts |> Enum.zip_with(&div(Enum.sum(&1), count))
    average = Float32.round(bright / count)
    brightest = Enum.max(mean)

    <<rgb::24>> =
      for part <- mean, into: <<>> do
        value =
          if brightest == 0,
            do: 0,
            else: trunc(Float32.round(Float32.round(part * average) / brightest))

        <<value>>
      end

    rgb
  end

  defp burning(explosion, key, dye),
    do: %{explosion | key => explosion[key] ++ [dye |> colour() |> elem(1)]}

  defp colour(dye), do: Map.fetch!(@dyes, ItemStack.component(dye, "minecraft:dye") || "white")

  defp patterned?(stack), do: Loom.layers(stack) != []

  defp life(stack) do
    most = ItemStack.component(stack, "minecraft:max_damage")
    damage = stack |> ItemStack.component("minecraft:damage") |> max(0) |> min(most)
    {most, most - damage}
  end

  # A template with a component of the inputs' under its own.
  defp under(template, name, value) do
    Rules.applied(template, template.count, %ItemStack{
      item_id: template.item_id,
      components: %{name => value}
    })
  end

  # `ItemStack.set`: a value that is the item's own leaves no patch, and none
  # takes the component away.
  defp set(nil, _name, _value), do: nil

  defp set(stack, name, nil) do
    ItemStack.normalize(%{
      stack
      | components: Map.delete(stack.components, name),
        removed: MapSet.put(stack.removed, name)
    })
  end

  defp set(stack, name, value) do
    ItemStack.normalize(%{
      stack
      | components: Map.put(stack.components, name, value),
        removed: MapSet.delete(stack.removed, name)
    })
  end
end
