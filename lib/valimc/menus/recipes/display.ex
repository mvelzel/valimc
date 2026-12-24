defmodule Valimc.Menus.Recipes.Display do
  @moduledoc """
  What the client draws of a recipe, in network form (`RecipeDisplay`,
  `SlotDisplay`, VMC-033i).
  """
  alias Valimc.Data.ComponentTypes
  alias Valimc.Protocol.{ItemStack, ItemTypes, Wire}

  # `RecipeDisplays` and `SlotDisplays`, by their place in the registry.
  @shapeless 0
  @shaped 1
  @furnace 2
  @stonecutter 3
  @smithing 4

  @empty 0
  @any_fuel 1
  @any_potion 2
  @only_with 3
  @item 4
  @stack 5
  @tag 6
  @dyed 7
  @trim 8
  @composite 10

  def shapeless(ingredients, result),
    do: bytes([@shapeless, list(ingredients), result, item("crafting_table")])

  def shaped(width, height, ingredients, result),
    do: bytes([@shaped, width, height, list(ingredients), result, item("crafting_table")])

  def furnace(input, result, station, time, experience) do
    bytes([@furnace, input, @any_fuel, result, item(station), Wire.varint(time)])
    |> Kernel.<>(<<experience::float-32>>)
  end

  def stonecutter(input, result),
    do: bytes([@stonecutter, input, result, item("stonecutter")])

  def smithing(template, base, addition, result),
    do: bytes([@smithing, template, base, addition, result, item("smithing_table")])

  # ## Slots

  def empty, do: <<@empty>>
  def item(name), do: bytes([@item, Wire.varint(ItemTypes.id(name))])
  def stack(%ItemStack{} = template), do: bytes([@stack, ItemStack.encode_template(template)])
  def ingredient(%{wire: wire}), do: bytes([@tag, wire])
  def any_potion(slot), do: bytes([@any_potion, slot])
  def only_with(slot, name), do: bytes([@only_with, slot, Wire.varint(ComponentTypes.id(name))])
  def dyed(dye, target), do: bytes([@dyed, dye, target])
  def trim(base, material, pattern), do: bytes([@trim, base, material, Wire.varint(pattern + 1)])
  def composite(slots), do: bytes([@composite, list(slots)])

  defp list(slots), do: [Wire.varint(length(slots)), slots]
  defp bytes(parts), do: IO.iodata_to_binary(parts)
end
