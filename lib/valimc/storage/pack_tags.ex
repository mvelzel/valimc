defmodule Valimc.Storage.PackTags do
  @moduledoc """
  Tags out of data packs (`TagLoader`): the entries of all packs together, from
  the last that replaces. A tag that names something missing which it does not
  call optional, or that holds itself, is left out.
  """
  require Logger
  alias Valimc.Text.Identifier

  @doc """
  The tags of `stacks` (`%{tag => [file]}`, `DataPack.stacks/4`), a file being its
  JSON or that JSON decoded. `find` gives what an element's name stands for, or nil
  for one that is not there.
  """
  def build(stacks, find) do
    entries =
      Map.new(stacks, fn {id, stack} ->
        {id,
         Enum.reduce(stack, [], fn file, entries ->
           case read(file) do
             {:ok, true, more} ->
               more

             {:ok, false, more} ->
               entries ++ more

             :error ->
               Logger.error("Couldn't read tag list #{id}")
               entries
           end
         end)}
      end)

    entries
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce(%{}, &build(&1, entries, find, &2))
    |> Map.reject(fn {_id, members} -> members == nil end)
  end

  defp read(bytes) when is_binary(bytes) do
    case JSON.decode(bytes) do
      {:ok, form} -> read(form)
      _ -> :error
    end
  end

  defp read(%{"values" => values} = file) when is_list(values) do
    with replace when is_boolean(replace) <- Map.get(file, "replace", false),
         entries = Enum.map(values, &entry/1),
         false <- :error in entries do
      {:ok, replace, entries}
    else
      _ -> :error
    end
  end

  defp read(_form), do: :error

  defp entry(%{"id" => name} = entry) when is_binary(name) do
    with required when is_boolean(required) <- Map.get(entry, "required", true),
         {named, _} <- entry(name) do
      {named, required}
    else
      _ -> :error
    end
  end

  defp entry("#" <> name), do: entry(:tag, name)
  defp entry(name) when is_binary(name), do: entry(:element, name)
  defp entry(_other), do: :error

  defp entry(kind, name) do
    case Identifier.parse(name) do
      {:ok, id} -> {{kind, id}, true}
      :error -> :error
    end
  end

  # Tags after the tags they hold; nil marks one that is being built or failed,
  # so a circle fails as a reference that is missing.
  defp build(id, entries, _find, built)
       when is_map_key(built, id) or not is_map_key(entries, id),
       do: built

  defp build(id, entries, find, built) do
    built =
      for({{:tag, held}, _} <- entries[id], do: held)
      |> Enum.reduce(Map.put(built, id, nil), &build(&1, entries, find, &2))

    {members, missing} =
      Enum.reduce(entries[id], {[], []}, fn {{kind, held}, required}, {members, missing} ->
        found =
          case kind do
            :element -> with element when element != nil <- find.(held), do: [element]
            :tag -> built[held]
          end

        cond do
          found != nil -> {[found | members], missing}
          required -> {members, [held | missing]}
          true -> {members, missing}
        end
      end)

    if missing == [] do
      Map.put(built, id, members |> Enum.reverse() |> Enum.concat() |> Enum.uniq())
    else
      Logger.error(
        "Couldn't load tag #{id} as it is missing following references: " <>
          Enum.join(Enum.reverse(missing), ", ")
      )

      built
    end
  end
end
