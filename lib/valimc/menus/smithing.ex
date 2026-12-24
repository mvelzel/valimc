defmodule Valimc.Menus.Smithing do
  @moduledoc """
  The smithing table's rules (VMC-038c), pure, over the smithing recipes in use
  (`Valimc.Menus.Recipes`): `result/3` is what `SmithingMenu.createResult`
  assembles from the template, the base and the addition. A transform (the
  netherite upgrade) turns the base into its result keeping every component (its
  enchantments, wear, trim and name); a trim puts the template's pattern and the
  addition's `provides_trim_material` on one of the base, unless the base wears
  that trim already.
  """
  alias Valimc.Menus.Recipes
  alias Valimc.Menus.Recipes.Rules
  alias Valimc.Protocol.ItemStack

  @trim "minecraft:trim"
  @places {"smithing_template", "smithing_base", "smithing_addition"}

  @doc "Whether `stack` may go in the menu's slot `slot` (0 template, 1 base, 2 addition)."
  def may_place?(slot, stack), do: Recipes.input?(elem(@places, slot), stack.item_id)

  @doc "The result of the inputs, or nil (`getRecipeFor` then `assemble`)."
  def result(template, base, addition) do
    with %{} = recipe <- recipe(template, base, addition), do: assemble(recipe, base, addition)
  end

  @doc "The name of the recipe of the inputs, or nil."
  def name(template, base, addition) do
    with %{name: name} <- recipe(template, base, addition), do: name
  end

  defp recipe(_template, nil, _addition), do: nil

  defp recipe(template, base, addition) do
    Enum.find(Recipes.table().smithing, fn recipe ->
      Rules.takes?(recipe.template, template) and Rules.takes?(recipe.base, base) and
        Rules.takes?(recipe.addition, addition)
    end)
  end

  defp assemble(%{kind: :smithing_transform, result: result}, base, _addition),
    do: Rules.applied(result, result.count, base)

  # `SmithingTrimRecipe.applyTrim`.
  defp assemble(%{kind: :smithing_trim, pattern: pattern}, base, addition) do
    case addition && ItemStack.component(addition, "minecraft:provides_trim_material") do
      nil ->
        nil

      material ->
        trim = %{"material" => material, "pattern" => pattern}

        if ItemStack.component(base, @trim) != trim do
          %{
            base
            | count: 1,
              components: Map.put(base.components, @trim, trim),
              removed: MapSet.delete(base.removed, @trim)
          }
        end
    end
  end
end
