defmodule Valimc.Commands.ComponentResolver do
  @moduledoc """
  `ComponentUtils.updateForEntity` for command text (VMC-053i): selectors become
  the display names they match (for the command source, `@s` being the source),
  scores their value in the objective's or the score's number format (`*` is
  who reads the text), translation arguments
  and `show_text` hovers resolve recursively, and the component's own style wins
  over the resolved contents' style. NBT text (`NbtContents`, VMC-053q1) shows
  what its path leads to in the data of the entities a selector picks, a
  block or a storage, or reads it as components (`interpret`).
  """
  alias Valimc.Text.{Error, NbtPath, NbtText}
  alias Valimc.Commands.{EntityData, ScoreHolders, Source, Targets}
  alias Valimc.Commands.Parser.Coordinates
  alias Valimc.World.{CommandStorage, Scoreboard}
  alias Valimc.Text

  @style ~w(color shadow_color bold italic underlined strikethrough obfuscated click_event hover_event insertion font)
  @depth 100

  def resolve(component, source), do: resolve(component, source, 0)

  defp resolve(component, _source, depth) when depth > @depth, do: component

  defp resolve({:compound, fields} = component, source, depth) do
    {:compound, contents} = contents(component, source, depth + 1)

    siblings =
      case fields["extra"] do
        nil -> []
        list -> Enum.map(Valimc.Data.NBT.items(list), &resolve(&1, source, depth + 1))
      end

    style =
      fields
      |> Map.take(@style)
      |> then(fn style ->
        case style["hover_event"] do
          {:compound, %{"action" => {:string, "show_text"}, "value" => value} = hover} ->
            Map.put(
              style,
              "hover_event",
              {:compound, Map.put(hover, "value", resolve(value, source, depth + 1))}
            )

          _ ->
            style
        end
      end)

    own_extra =
      case contents["extra"] do
        nil -> []
        list -> Valimc.Data.NBT.items(list)
      end

    merged = Map.merge(Map.delete(contents, "extra"), style)

    case own_extra ++ siblings do
      [] -> {:compound, merged}
      extra -> {:compound, Map.put(merged, "extra", Valimc.Data.NBT.list(extra))}
    end
  end

  defp contents({:compound, %{"selector" => {:string, text}} = fields}, source, depth) do
    {selector, _} =
      Valimc.Text.Selector.parse(Valimc.Text.Reader.new(text), source.level >= 2)

    names = Enum.map(Targets.entities(source, selector), &Source.display_name/1)

    case fields["separator"] do
      nil -> Text.join(names)
      separator -> Text.join(names, resolve(separator, source, depth))
    end
  end

  defp contents({:compound, %{"score" => {:compound, score}}}, source, _depth) do
    %{"name" => {:string, name}, "objective" => {:string, objective}} = score
    objective = Scoreboard.objective(objective)
    score = objective && Scoreboard.score(score_name(name, source), objective.name)

    case score && (score.format || objective.format) do
      nil when score != nil -> Text.literal(Integer.to_string(score.value))
      {:styled, style} -> Text.literal(Integer.to_string(score.value)) |> Text.style(style)
      {:fixed, contents} -> contents
      _ -> Text.empty()
    end
  end

  defp contents({:compound, %{"nbt" => {:string, text}} = fields}, source, depth) do
    {:ok, path} = NbtPath.of(text)

    found =
      for tag <- data(fields, source),
          {:ok, tags} <- [NbtPath.get(path, tag)],
          tag <- tags,
          do: tag

    shown =
      cond do
        fields["interpret"] == {:byte, 1} ->
          for tag <- found, {:ok, component} <- [Text.Codec.decode(tag)] do
            resolve(component, source, depth)
          end

        fields["plain"] == {:byte, 1} ->
          Enum.map(found, &NbtText.component(&1, :plain))

        true ->
          Enum.map(found, &NbtText.component/1)
      end

    separator =
      if fields["separator"],
        do: resolve(fields["separator"], source, depth),
        else: Text.literal(", ")

    # Each after the first is appended to it.
    case shown do
      [] ->
        Text.empty()

      [first | rest] ->
        Enum.reduce(rest, first, &(&2 |> Text.append(separator) |> Text.append(&1)))
    end
  end

  defp contents({:compound, %{"translate" => key} = fields}, source, depth) do
    base = %{"translate" => key}
    base = if fields["fallback"], do: Map.put(base, "fallback", fields["fallback"]), else: base

    case fields["with"] do
      nil ->
        {:compound, base}

      args ->
        resolved =
          Enum.map(Valimc.Data.NBT.items(args), fn
            {:compound, _} = component -> resolve(component, source, depth)
            primitive -> primitive
          end)

        {:compound, Map.put(base, "with", Valimc.Data.NBT.list(resolved))}
    end
  end

  defp contents({:compound, %{"fallback" => {:compound, _} = fallback} = fields}, source, depth),
    do:
      {:compound,
       fields
       |> Map.drop(["extra" | @style])
       |> Map.put("fallback", resolve(fallback, source, depth))}

  defp contents({:compound, fields}, _source, _depth),
    do: {:compound, Map.drop(fields, ["extra" | @style])}

  # `DataSource.getData`.
  defp data(%{"entity" => {:string, text}}, source) do
    {selector, _} = Valimc.Text.Selector.parse(Valimc.Text.Reader.new(text), true)
    for {_, tag} <- EntityData.read(Targets.entities(source, selector)), do: tag
  end

  defp data(%{"block" => {:string, text}}, source) do
    with {:ok, {coordinates, _}} <-
           Error.catching(fn -> Coordinates.block_pos(Valimc.Text.Reader.new(text)) end),
         position = Source.block_pos(source, coordinates),
         {:ok, %{^position => tag}} when tag != nil <-
           Valimc.World.BoxEdit.data(source.dimension, [position]),
         do: [tag],
         else: (_ -> [])
  end

  defp data(%{"storage" => {:string, id}}, _source), do: [CommandStorage.get(id)]

  defp score_name("*", source), do: source.recipient || (source.player && source.player.name)

  defp score_name(name, source) do
    argument =
      if String.starts_with?(name, "@") do
        {selector, _} = Valimc.Text.Selector.parse(Valimc.Text.Reader.new(name), true)
        {:selector, selector}
      else
        {:name, name}
      end

    case argument do
      {:selector, selector} ->
        case Targets.entities(source, selector) do
          [] -> name
          [entity] -> ScoreHolders.holder(entity).name
          _ -> Error.fail!("argument.entity.toomany")
        end

      argument ->
        ScoreHolders.one(source, argument).name
    end
  end
end
