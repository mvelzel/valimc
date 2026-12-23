defmodule Valimc.Living.OwnAttributes do
  @moduledoc """
  The base values and modifiers an entity has of its own (vanilla's
  `AttributeInstance`, VMC-053q6): `%{name => %{base: float | nil, modifiers:
  [{id, amount, operation}]}}`, only the attributes that have one. A nil base
  is the type's. What equipment, enchantments and effects add is worked out
  where a value is used, and given here as `derived`.
  """
  alias Valimc.Living.Attributes

  @type modifier :: {String.t(), number, 0..2}
  @type t :: %{String.t() => %{base: float | nil, modifiers: [modifier]}}
  @type op ::
          :value
          | :base
          | :modifiers
          | {:modifier, String.t()}
          | {:set_base, float}
          | :reset_base
          | {:add, modifier}
          | {:remove, String.t()}

  # More than any use has, so that a saved player stays small.
  @max_modifiers 1024
  @largest 1.7976931348623157e308

  @doc """
  `op` on attribute `name` of an entity whose type gives it `base`: `{:ok,
  answer}` for what reads, `{:changed, own}` for what writes, or `{:error,
  :no_modifier | :modifier_present | :derived | :too_many}` (`:derived`: the
  modifier is not the entity's own).
  """
  def run(own, name, op, base, derived) do
    entry = Map.get(own, name, %{base: nil, modifiers: []})
    all = derived ++ entry.modifiers

    case op do
      :value ->
        {:ok, Attributes.value(name, entry.base || base, all)}

      :base ->
        {:ok, entry.base || base}

      :modifiers ->
        {:ok, for({id, _, _} <- all, do: id)}

      {:modifier, id} ->
        case List.keyfind(all, id, 0) do
          {_, amount, _} -> {:ok, amount * 1.0}
          nil -> {:error, :no_modifier}
        end

      {:set_base, value} ->
        {:changed, put(own, name, %{entry | base: value})}

      :reset_base ->
        {:changed, put(own, name, %{entry | base: nil})}

      {:add, {id, _, _} = modifier} ->
        cond do
          List.keymember?(all, id, 0) -> {:error, :modifier_present}
          length(entry.modifiers) >= @max_modifiers -> {:error, :too_many}
          true -> {:changed, put(own, name, %{entry | modifiers: entry.modifiers ++ [modifier]})}
        end

      {:remove, id} ->
        cond do
          List.keymember?(entry.modifiers, id, 0) ->
            modifiers = List.keydelete(entry.modifiers, id, 0)
            {:changed, put(own, name, %{entry | modifiers: modifiers})}

          List.keymember?(derived, id, 0) ->
            {:error, :derived}

          true ->
            {:error, :no_modifier}
        end
    end
  end

  defp put(own, name, %{base: nil, modifiers: []}), do: Map.delete(own, name)
  defp put(own, name, entry), do: Map.put(own, name, entry)

  @doc "`{base, modifiers}` of attribute `name` with what is derived and the entity's own."
  def merge(own, name, base, derived) do
    case own do
      %{^name => entry} -> {entry.base || base, derived ++ entry.modifiers}
      _ -> {base, derived}
    end
  end

  @doc "The base values alone, which a new life keeps (`AttributeMap.assignBaseValues`)."
  def bases(own) do
    for {name, %{base: base}} <- own,
        base != nil,
        into: %{},
        do: {name, %{base: base, modifiers: []}}
  end

  def valid?(own) when is_map(own) do
    Enum.all?(own, fn {name, entry} ->
      Attributes.known?(name) and match?(%{base: _, modifiers: _}, entry) and
        map_size(entry) == 2 and entry != %{base: nil, modifiers: []} and
        (entry.base == nil or is_float(entry.base)) and
        length(entry.modifiers) <= @max_modifiers and
        Enum.all?(entry.modifiers, &modifier?/1)
    end)
  end

  def valid?(_), do: false

  defp modifier?({id, amount, op}),
    do: is_binary(id) and is_float(amount) and abs(amount) <= @largest and op in 0..2

  defp modifier?(_), do: false
end
