defmodule Valimc.Commands.Recipes do
  @moduledoc """
  `/recipe` (VMC-008a), vanilla's `RecipeCommand`: players learn or forget one
  recipe, or all there are.
  """
  alias Valimc.Commands.{Feedback, Remote, Source, Targets}
  alias Valimc.Menus.Recipes
  alias Valimc.Text
  alias Valimc.Text.Error

  def recipe(%{"targets" => targets, literals: [action | _]} = arguments, source) do
    players = Targets.required_players(source, targets)
    op = {:recipes, String.to_existing_atom(action), names(arguments)}

    changed =
      for {player, count} <- Remote.run_all!(players, fn _ -> op end),
          is_integer(count) and count > 0,
          do: {player, count}

    total = changed |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    key = "commands.recipe.#{action}."

    case changed do
      [] ->
        Error.fail!(key <> "failed", [])

      [{player, _}] ->
        Feedback.success(
          source,
          Text.translatable(key <> "success.single", [total, Source.display_name(player)])
        )

      many ->
        Feedback.success(
          source,
          Text.translatable(key <> "success.multiple", [total, length(many)])
        )
    end

    total
  end

  defp names(%{"recipe" => name}) do
    if Recipes.learnable?(name), do: [name], else: Error.fail!("recipe.notFound", [name])
  end

  defp names(_all), do: Recipes.learnable()
end
