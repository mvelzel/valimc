defmodule Valimc.Commands.Enchant do
  @moduledoc """
  `/enchant` (`EnchantCommand`, VMC-053q4): an enchantment added to what the
  targets hold, changed where the item is kept (a player's session, a mob's
  section) as the item is then.
  """
  alias Valimc.Commands.{EntityData, Feedback, Remote, Source, Targets}
  alias Valimc.Data.{EntityTypes, Registries, Tags}
  alias Valimc.Menus.Anvil
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.Text.Render
  alias Valimc.World.Region

  def enchant(%{"targets" => selector, "enchantment" => enchantment} = arguments, source) do
    level = Map.get(arguments, "level", 1)
    targets = Targets.required_any(source, selector)
    max = Anvil.max_level(enchantment)
    if level > max, do: Error.fail!("commands.enchant.failed.level", [level, max])

    enchant = &added(&1, enchantment, level)
    {bodies, players} = Enum.split_with(targets, &match?(%{kind: :body}, &1))

    tracked =
      Enum.map(bodies, fn body ->
        if EntityTypes.living?(body.type),
          do:
            {body,
             EntityData.owned(
               body.section,
               &Region.change_entity_slot(&1, body.uuid, :mainhand, enchant)
             )},
          else: {body, {:error, :not_living}}
      end) ++ Remote.run_all(players, fn _ -> {:change_held, enchant} end)

    enchanted = for {target, {:ok, _}} <- tracked, do: target

    case {enchanted, tracked} do
      {[], [{target, {:error, reason}}]} -> refuse!(target, reason)
      {[], _} -> Error.fail!("commands.enchant.failed")
      _ -> :ok
    end

    name = full_name(enchantment, level)
    Feedback.targets(source, enchanted, "commands.enchant.success", [name])
    length(enchanted)
  end

  defp refuse!(target, :not_living),
    do: Error.fail!("commands.enchant.failed.entity", name(target))

  defp refuse!(target, :no_item),
    do: Error.fail!("commands.enchant.failed.itemless", name(target))

  defp refuse!(_target, {:incompatible, item}),
    do: Error.fail!("commands.enchant.failed.incompatible", [item])

  defp refuse!(_target, _gone), do: Error.fail!("commands.enchant.failed")

  defp name(target), do: [target |> Source.display_name() |> Render.string()]

  # What the owner of an item makes of it.
  defp added(nil, _enchantment, _level), do: {:error, :no_item}

  defp added(stack, enchantment, level) do
    with :error <- Anvil.add(stack, enchantment, level),
         do: {:error, {:incompatible, Anvil.hover(stack)}},
         else: ({:ok, stack} -> {:ok, stack, :added})
  end

  # `Enchantment.getFullname`: a color of the description's own stays.
  defp full_name(enchantment, level) do
    color = if Anvil.curse?(enchantment), do: "red", else: "gray"
    text = description(enchantment)
    text = if match?({_, %{"color" => _}}, text), do: text, else: Text.color(text, color)

    if level == 1 and Anvil.max_level(enchantment) == 1,
      do: text,
      else:
        text
        |> Text.append(Text.literal(" "))
        |> Text.append(Text.translatable("enchantment.level.#{level}"))
  end

  defp description(enchantment) do
    case Registries.elements(Tags.current(), "minecraft:enchantment") do
      %{^enchantment => %{tag: {:compound, %{"description" => {:string, text}}}}} ->
        Text.literal(text)

      %{^enchantment => %{tag: {:compound, %{"description" => text}}}} ->
        text

      _ ->
        "minecraft:" <> name = enchantment
        Text.translatable("enchantment.minecraft." <> name)
    end
  end
end
