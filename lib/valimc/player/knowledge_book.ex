defmodule Valimc.Player.KnowledgeBook do
  @moduledoc """
  A knowledge book (`KnowledgeBookItem`, VMC-053r5): using it uses it up and
  teaches the recipes in its `recipes`, all or, when one does not exist, none.
  """
  require Logger
  alias Valimc.Menus.Recipes
  alias Valimc.Player.{Placement, RecipeBook, Swing}
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @book ItemTypes.id("knowledge_book")

  def book?(%ItemStack{item_id: @book}), do: true
  def book?(_), do: false

  def use(state, hand, stack) do
    names = ItemStack.component(stack, "minecraft:recipes") || []
    unknown = Enum.find(names, &(Recipes.get(&1) == nil))
    if unknown, do: Logger.error("Invalid recipe: #{unknown}")
    used = Placement.use_one(state, hand)

    if names == [] or unknown do
      used
    else
      used = RecipeBook.learn(used, names)
      Swing.item(used, hand, stack)
    end
  end
end
