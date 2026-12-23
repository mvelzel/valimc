defmodule Valimc.Commands.Attribute do
  @moduledoc """
  `/attribute` (`AttributeCommand`, VMC-053q6): the base value and modifiers of
  one living entity, read and changed by the section or session that owns it
  (`Valimc.Living.OwnAttributes`).
  """
  alias Valimc.Commands.{EntityData, Feedback, Remote, Source, Targets}
  alias Valimc.Data.EntityTypes
  alias Valimc.Text
  alias Valimc.Text.{Error, Render}
  alias Valimc.World.Region

  @operations %{"add_value" => 0, "add_multiplied_base" => 1, "add_multiplied_total" => 2}

  @doc "The modifiers an entity has, to remove or read."
  def suggest(_path, %{"target" => selector, "attribute" => name}, source) do
    {:ok, ids} = source |> Targets.single_any(selector) |> ask(name, :modifiers)
    {:resources, ids}
  end

  def suggest(_path, _arguments, _source), do: {:resources, []}

  def attribute(%{"target" => selector, "attribute" => name} = arguments, source) do
    target = Targets.single_any(source, selector)
    words = arguments.literals

    if player?(target) or EntityTypes.living?(target.type),
      do: run(words, arguments, source, target, name),
      else: Error.fail!("commands.attribute.failed.entity", [shown(target)])
  end

  defp run(["get"], arguments, source, target, name),
    do: read(source, target, name, :value, arguments, "value.get", [])

  defp run(["base", "get"], arguments, source, target, name),
    do: read(source, target, name, :base, arguments, "base_value.get", [])

  defp run(["modifier", "value", "get"], %{"id" => id} = arguments, source, target, name),
    do: read(source, target, name, {:modifier, id}, arguments, "modifier.value.get", [id])

  defp run(["base", "set"], %{"value" => value}, source, target, name),
    do: write(source, target, name, {:set_base, value}, "base_value.set", [], [value])

  defp run(["base", "reset"], _arguments, source, target, name) do
    {:ok, base} = change!(target, name, :reset_base, :base)
    say(source, "base_value.reset", [label(name), Source.display_name(target), base])
    1
  end

  defp run(["modifier", "add", operation], %{"id" => id, "value" => value}, source, target, name) do
    modifier = {id, value, Map.fetch!(@operations, operation)}
    write(source, target, name, {:add, modifier}, "modifier.add", [id], [])
  end

  defp run(["modifier", "remove"], %{"id" => id}, source, target, name),
    do: write(source, target, name, {:remove, id}, "modifier.remove", [id], [])

  defp read(source, target, name, op, arguments, key, before) do
    {:ok, value} = ask!(target, name, op)
    say(source, key, before ++ [label(name), Source.display_name(target), value])
    int(value, Map.get(arguments, "scale", 1.0))
  end

  defp write(source, target, name, op, key, before, rest) do
    {:ok, _} = ask!(target, name, op)
    say(source, key, before ++ [label(name), Source.display_name(target)] ++ rest)
    1
  end

  defp change!(target, name, op, answer) do
    {:ok, _} = ask!(target, name, op)
    ask!(target, name, answer)
  end

  defp ask!(target, name, op) do
    case ask(target, name, op) do
      {:ok, _} = answer -> answer
      {:error, reason} -> refuse!(reason, target, name, op)
      _gone -> refuse!(:gone, target, name, op)
    end
  end

  defp ask(target, name, op) do
    if player?(target),
      do: Remote.run!(target, {:attribute, name, op}),
      else: EntityData.owned(target.section, &Region.attribute(&1, target.uuid, name, op))
  end

  defp refuse!(:no_attribute, target, name, _op),
    do: Error.fail!("commands.attribute.failed.no_attribute", [shown(target), label(name)])

  defp refuse!(:no_modifier, target, name, op),
    do: Error.fail!("commands.attribute.failed.no_modifier", [label(name), shown(target), id(op)])

  defp refuse!(:modifier_present, target, name, op) do
    Error.fail!(
      "commands.attribute.failed.modifier_already_present",
      [id(op), label(name), shown(target)]
    )
  end

  defp refuse!(:derived, _target, _name, op),
    do:
      Error.refuse!("#{id(op)} comes from an item, an effect or the game mode: not supported yet")

  defp refuse!(:too_many, _target, name, _op),
    do: Error.refuse!("#{name} already has the most modifiers ValiMC keeps")

  defp refuse!(:unsupported, _target, name, _op),
    do: Error.refuse!("Changing #{name} of a player is not supported yet")

  defp refuse!(_gone, _target, _name, _op), do: Error.fail!("argument.entity.notfound.entity")

  defp id({:modifier, id}), do: id
  defp id({:remove, id}), do: id
  defp id({:add, {id, _, _}}), do: id

  defp say(source, key, arguments) do
    message = Text.translatable("commands.attribute.#{key}.success", arguments)
    Feedback.success(source, message, false)
  end

  defp label("minecraft:" <> name), do: Text.translatable("attribute.name." <> name)
  # An error's names are text already (`Component.translatableEscape`).
  defp shown(target), do: target |> Source.display_name() |> Render.string()

  # Java's cast of a double to an int.
  defp int(value, scale) do
    trunc(max(-2_147_483_648.0, min(2_147_483_647.0, value * scale)))
  rescue
    ArithmeticError ->
      if value < 0 == scale < 0, do: 2_147_483_647, else: -2_147_483_648
  end

  defp player?(target), do: not match?(%{kind: :body}, target)
end
