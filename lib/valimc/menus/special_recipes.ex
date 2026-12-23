defmodule Valimc.Menus.SpecialRecipes do
  @moduledoc """
  Crafting recipes that read their ingredients (`CustomRecipe`): the result
  depends on the stacks, not only on their items. Each recipe here answers
  `{:ok, name, result, left}`, where `left` is what stays in each cell (nil for
  nothing), or `:none`. VMC-033 adds the rest.
  """
  alias Valimc.Protocol.{Books, Data, ItemStack, ItemTypes, PotionContents}

  @arrow ItemTypes.id("arrow")
  @lingering ItemTypes.id("lingering_potion")
  @tipped ItemTypes.id("tipped_arrow")
  @written_book ItemTypes.id("written_book")
  @blank_books MapSet.new(Data.tags()["minecraft:item"]["minecraft:book_cloning_target"])

  @doc "The special recipe of `grid`, four or nine stacks row by row."
  def match(grid) do
    # Only grids with one of these are worth a closer look.
    cond do
      Enum.any?(grid, &item?(&1, @written_book)) -> copied_book(grid)
      Enum.any?(grid, &item?(&1, @lingering)) -> tipped_arrows(grid)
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

  defp item?(%ItemStack{item_id: id}, id), do: true
  defp item?(_, _), do: false
end
