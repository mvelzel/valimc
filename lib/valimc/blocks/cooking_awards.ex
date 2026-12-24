defmodule Valimc.Blocks.CookingAwards do
  @moduledoc "Pure bounded XP decisions of a furnace's earned output; its owner applies one with the withdrawal that clears the credit."
  alias Valimc.Data.Float32
  alias Valimc.Blocks.CookingRecipes
  @max_int 2_147_483_647
  @draw_scale 16_777_216

  @doc "The recipes of `uses` that are still there (`RecipeManager.byKey`)."
  def known(uses),
    do: Map.filter(uses, fn {name, _} -> CookingRecipes.experience(name) != :error end)

  @doc "Plan all stored uses with explicit unsigned 24-bit nextFloat samples keyed by recipe."
  def plan(uses, draws \\ %{})

  def plan(uses, draws)
      when is_map(uses) and is_map(draws) do
    rows =
      uses
      |> known()
      |> Enum.sort()
      |> Enum.map(fn {recipe, count} ->
        true = is_integer(count) and count in 1..@max_int
        {:ok, xp} = CookingRecipes.experience(recipe)
        product = Float32.round(Float32.round(count) * xp)

        # Native integer saturation/wrap at extreme edited counts must not erase credit.
        if product > @max_int, do: throw({:award_error, :experience_limit})
        # One that costs experience gives none.
        whole = floor(max(product, 0.0))
        {recipe, count, whole, Float32.round(max(product, 0.0) - Float32.round(whole))}
      end)

    true =
      Enum.all?(draws, fn {recipe, sample} ->
        Map.has_key?(uses, recipe) and is_integer(sample) and sample in 0..(@draw_scale - 1)
      end)

    {awards, total, used} =
      Enum.reduce(rows, {[], 0, %{}}, fn {recipe, count, whole, fraction},
                                         {awards, total, used} ->
        {amount, used} =
          if fraction == 0.0 do
            {whole, used}
          else
            sample =
              case Map.fetch(draws, recipe) do
                {:ok, sample} -> sample
                :error -> throw({:award_error, :missing_award_draw})
              end

            {whole + if(sample / @draw_scale < fraction, do: 1, else: 0),
             Map.put(used, recipe, sample)}
          end

        if total + amount > @max_int, do: throw({:award_error, :experience_limit})
        award = %{recipe: recipe, uses: count, experience: amount}
        {[award | awards], total + amount, used}
      end)

    {:ok, %{recipes: Enum.reverse(awards), experience: total, draws_used: used}}
  rescue
    _ -> {:error, :invalid_cooking_award}
  catch
    {:award_error, reason} -> {:error, reason}
  end

  def plan(_, _), do: {:error, :invalid_cooking_award}
end
