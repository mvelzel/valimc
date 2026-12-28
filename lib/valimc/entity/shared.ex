defmodule Valimc.Entity.Shared do
  @moduledoc """
  One copy of what many mobs of a group have alike (VMC-100): what observers are
  shown of them, their data, type and dimensions.

  A section comes to its group in a message, which writes out each term as often
  as it is referred to: a mob's row then holds what it shows once in its entry,
  once in its view and once at its tracker, some 10 KB of the group's heap a mob,
  which each full collection copies. Most cows are shown alike.

  The copies are the calling process's own, and it starts over at #{4096}.
  """
  alias Valimc.Entity.NativeBody

  @terms {__MODULE__, :terms}
  @limit 4096

  @doc "The process's own copy of `term`."
  def term(term) when is_tuple(term) or is_map(term) or is_binary(term) do
    terms = Process.get(@terms, %{})

    case terms do
      %{^term => kept} ->
        kept

      _ ->
        terms = if map_size(terms) < @limit, do: terms, else: %{}
        Process.put(@terms, Map.put(terms, term, term))
        term
    end
  end

  def term(term), do: term

  @doc "A native mob's row with what others have too shared; another body as it is."
  def body(%NativeBody{} = row) do
    %{
      row
      | shown: term(row.shown),
        data: term(row.data),
        type: term(row.type),
        dimensions: term(row.dimensions)
    }
  end

  def body(body), do: body

  @doc "`entries` (`%{id => %{body: body}}`) with their mobs' rows shared."
  def bodies(entries) do
    Map.new(entries, fn
      {id, %{body: %NativeBody{} = row} = entry} -> {id, %{entry | body: body(row)}}
      other -> other
    end)
  end
end
