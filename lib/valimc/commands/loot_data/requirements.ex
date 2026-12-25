defmodule Valimc.Commands.LootData.Requirements do
  @moduledoc """
  What an enchantment's effect asks before it works (`ConditionalEffect.requirements`,
  VMC-008c2): a loot condition, read as any other, that only asks for what is known when
  the effect runs (`LootContextParamSets`) and names no element of a pack, since
  enchantments are there before those.
  """
  alias Valimc.Commands.LootData
  alias Valimc.Data.Environment
  alias Valimc.Text

  @entity ~w(this_entity origin)
  @known %{
    damage: @entity ++ ~w(damage_source direct_attacking_entity attacking_entity),
    item: ~w(tool),
    location: @entity ++ ~w(enchantment_active),
    entity: @entity,
    block: @entity ++ ~w(block_state)
  }
  @targets %{
    "this" => "this_entity",
    "attacker" => "attacking_entity",
    "direct_attacker" => "direct_attacking_entity",
    "attacking_player" => "last_damage_player"
  }

  @doc "`:ok` for a condition an effect may have that is asked `asked`, or `{:error, reason}`."
  def check(asked, json) do
    with {:ok, term} <- LootData.read(:predicate, Text.from_json(json)) do
      needed = [needs(term)] |> List.flatten() |> Enum.uniq()

      cond do
        :element in needed ->
          {:error, "References not allowed"}

        (missing = needed -- @known[asked]) != [] ->
          names = Enum.map_join(missing, ", ", &"<parameter minecraft:#{&1}>")
          {:error, "Parameters [#{names}] are not provided in this context"}

        true ->
          :ok
      end
    end
  end

  # ## Conditions

  defp needs({:ref, _, _}), do: :element
  defp needs({:tagged, _, _}), do: :element
  defp needs({:not, term}), do: needs(term)
  defp needs({:entity, target, _}), do: ["origin", param(target)]

  defp needs({:scores, target, scores}),
    do: [param(target) | Enum.map(scores, &range(elem(&1, 1)))]

  defp needs({:block, _}), do: "block_state"
  defp needs({:tool, _}), do: "tool"
  defp needs({:table_bonus, _, _}), do: "tool"
  defp needs({:source, _}), do: ["origin", "damage_source"]
  defp needs({:place, _, _}), do: "origin"

  defp needs({:attribute, name, _}), do: needs({:attribute, name})

  defp needs({:attribute, name}),
    do: if(Environment.attribute(name)["positional"], do: "origin", else: [])

  defp needs({:enchantment_active, _}), do: "enchantment_active"
  defp needs({:enchanted_chance, _, _, _}), do: "attacking_entity"
  defp needs(:survives_explosion), do: "explosion_radius"
  defp needs(:killed_by_player), do: "last_damage_player"
  defp needs({:time, _, _, test}), do: range(test)
  defp needs({kind, value, test}) when kind in [:int, :float], do: [needs(value), range(test)]

  # ## Numbers

  defp needs({:score, {:context, target}, _, fallback}), do: [param(target), needs(fallback)]
  defp needs({:score, _, _, fallback}), do: needs(fallback)
  defp needs({:storage, _, _, fallback}), do: needs(fallback)

  defp needs({:cases, cases, default}),
    do: [needs(default) | Enum.map(cases, fn {test, value} -> [needs(test), needs(value)] end)]

  defp needs({:weighted, choices, _}), do: Enum.map(choices, &needs(elem(&1, 0)))

  # Every other one holds others, or nothing that needs anything.
  defp needs(list) when is_list(list), do: Enum.map(list, &needs/1)
  defp needs(term) when is_tuple(term), do: term |> Tuple.to_list() |> tl() |> Enum.map(&needs/1)
  defp needs(_), do: []

  defp range({:between, min, max}), do: [needs(min), needs(max)]
  defp range({:exactly, number}), do: needs(number)

  defp param(target), do: Map.get(@targets, target, target)
end
