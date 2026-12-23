defmodule Valimc.Menus.SpecialRecipes do
  @moduledoc """
  Crafting recipes that read their ingredients (`CustomRecipe`): the result
  depends on the stacks, not only on their items. Each recipe here answers
  `{:ok, name, result, left}`, where `left` is what stays in each cell (nil for
  nothing), or `:none`. VMC-033 adds the rest.
  """
  alias Valimc.Menus.{Loom, MapItems}
  alias Valimc.Protocol.{Books, Data, ItemStack, ItemTypes, PotionContents}

  @arrow ItemTypes.id("arrow")
  @empty_map ItemTypes.id("map")
  @lingering ItemTypes.id("lingering_potion")
  @paper ItemTypes.id("paper")
  @shield ItemTypes.id("shield")
  @tipped ItemTypes.id("tipped_arrow")
  @written_book ItemTypes.id("written_book")
  @blank_books MapSet.new(Data.tags()["minecraft:item"]["minecraft:book_cloning_target"])

  @doc "The special recipe of `grid`, four or nine stacks row by row."
  def match(grid) do
    # Only grids with one of these are worth a closer look.
    cond do
      Enum.any?(grid, &item?(&1, @written_book)) -> copied_book(grid)
      Enum.any?(grid, &item?(&1, @lingering)) -> tipped_arrows(grid)
      Enum.any?(grid, &MapItems.clonable?/1) -> map(grid)
      Enum.any?(grid, &(Loom.banner(&1) != nil)) -> banner(grid)
      true -> :none
    end
  end

  # `BookCloningRecipe`: a written book that is no copy of a copy, and one blank
  # book for each copy. The book itself stays.
  defp copied_book(grid) do
    {books, others} = grid |> Enum.reject(&is_nil/1) |> Enum.split_with(&item?(&1, @written_book))

    with [book] <- books,
         true <- others != [] and Enum.all?(others, &MapSet.member?(@blank_books, &1.item_id)),
         %{"generation" => generation} when generation in 0..1 <- Books.content(book),
         true <- length(others) <= ItemStack.max_stack_size(book) do
      copy = Books.copied(%{book | count: length(others)})
      left = for stack <- grid, do: if(item?(stack, @written_book), do: %{stack | count: 1})
      {:ok, "minecraft:book_cloning", copy, left}
    else
      _ -> :none
    end
  end

  # `TippedArrowRecipe` (VMC-034o): a lingering potion ringed by eight arrows.
  defp tipped_arrows([_, _, _, _, potion, _, _, _, _] = grid) do
    if item?(potion, @lingering) and
         grid |> List.delete_at(4) |> Enum.all?(&item?(&1, @arrow)) do
      contents = %{"minecraft:potion_contents" => PotionContents.of(potion)}
      result = %ItemStack{item_id: @tipped, count: 8, components: contents}
      {:ok, "minecraft:tipped_arrow", result, List.duplicate(nil, 9)}
    else
      :none
    end
  end

  defp tipped_arrows(_), do: :none

  # `map_cloning` (VMC-051d1): a map and an empty one for each copy; the map
  # itself is one of what comes out. `map_extending`: a map ringed by paper.
  defp map(grid) do
    {maps, others} = grid |> Enum.reject(&is_nil/1) |> Enum.split_with(&MapItems.clonable?/1)

    case maps do
      [map] when others != [] ->
        cond do
          Enum.all?(others, &item?(&1, @empty_map)) ->
            copies = %{map | count: 1 + length(others)}
            {:ok, "minecraft:map_cloning", copies, List.duplicate(nil, length(grid))}

          ringed?(grid, others) and MapItems.extendable?(map) and larger?(map) ->
            result = MapItems.pending(map, :scale)
            {:ok, "minecraft:map_extending", result, List.duplicate(nil, 9)}

          true ->
            :none
        end

      _ ->
        :none
    end
  end

  defp ringed?(grid, others),
    do:
      length(others) == 8 and MapItems.clonable?(Enum.at(grid, 4)) and
        Enum.all?(others, &item?(&1, @paper))

  defp larger?(map) do
    header = MapItems.header(map)
    header != nil and header.scale < 4
  end

  # `ShieldDecorationRecipe`: a banner goes on a shield without patterns.
  # `BannerDuplicateRecipe`: a patterned banner and a blank one of its colour
  # make a copy; the patterned one stays.
  defp banner(grid) do
    case Enum.reject(grid, &is_nil/1) do
      [a, b] ->
        {[banner | others], rest} =
          Enum.split_with([a, b], &(Loom.banner(&1) != nil))

        case {others, rest} do
          {[], [shield]} -> shield(grid, banner, shield)
          {[other], []} -> copied_banner(grid, banner, other)
        end

      _ ->
        :none
    end
  end

  defp shield(grid, banner, shield) do
    if item?(shield, @shield) and Loom.layers(shield) == [] do
      patterns = ItemStack.component(banner, "minecraft:banner_patterns")
      own = Map.delete(shield.components, "minecraft:banner_patterns")
      own = if patterns, do: Map.put(own, "minecraft:banner_patterns", patterns), else: own

      result = %{
        shield
        | count: 1,
          components: Map.put(own, "minecraft:base_color", Loom.banner(banner)),
          removed:
            shield.removed
            |> MapSet.delete("minecraft:base_color")
            |> then(
              &if(patterns,
                do: MapSet.delete(&1, "minecraft:banner_patterns"),
                else: MapSet.put(&1, "minecraft:banner_patterns")
              )
            )
      }

      {:ok, "minecraft:shield_decoration", ItemStack.normalize(result),
       List.duplicate(nil, length(grid))}
    else
      :none
    end
  end

  defp copied_banner(grid, a, b) do
    counts = {length(Loom.layers(a)), length(Loom.layers(b))}
    source = if counts |> elem(0) > 0, do: a, else: b

    if Loom.banner(a) == Loom.banner(b) and Enum.min_max(Tuple.to_list(counts)) |> copies?() do
      left = for stack <- grid, do: if(stack == source, do: %{stack | count: 1})

      {:ok, "minecraft:#{Loom.banner(a)}_banner_duplicate", %{source | count: 1}, left}
    else
      :none
    end
  end

  defp copies?({blank, patterned}), do: blank == 0 and patterned in 1..Loom.most()

  defp item?(%ItemStack{item_id: id}, id), do: true
  defp item?(_, _), do: false
end
