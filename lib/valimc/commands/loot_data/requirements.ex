defmodule Valimc.Commands.LootData.Requirements do
  @moduledoc """
  What an enchantment's effect asks before it works (`ConditionalEffect.requirements`,
  VMC-008c2): a loot condition, read as any other, that only asks for what is known when
  the effect runs (`LootContextParamSets`) and names no element of a pack, since
  enchantments are there before those.

  What the engine cannot read of them (`Valimc.Living.Enchant`) is asked of `prepare/1`'s
  function in play (VMC-008c7), by the process the effect works in, which calls nobody:
  an entity is there as that process knows it.
  """
  import Bitwise, only: [<<<: 2]
  alias Valimc.Commands.LootData
  alias Valimc.Commands.LootData.{Conditions, Context}
  alias Valimc.Data.{EnchantmentParts, Environment, JavaRandom, Tags}
  alias Valimc.Living.Enchant
  alias Valimc.{Native, Text}
  alias Valimc.Protocol.DamageTypes
  alias Valimc.World.Dimension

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

  @doc """
  Reads the requirements of the enchantments in `tags`, as `Tags.current/0` has them: a
  function that has them answered in play from then on.
  """
  def prepare(tags) do
    conditions = EnchantmentParts.read!(tags).requirements

    fn ->
      # Only once there is something to ask: vanilla's own are all read by the engine.
      if Native.enchant_asks(),
        do: conditions |> read(tags) |> answers() |> Enchant.put_answers(),
        else: Enchant.put_answers(nil)
    end
  end

  defp read(conditions, tags) do
    Tags.reading(tags, fn ->
      for json <- conditions do
        {:ok, term} = LootData.read(:predicate, Text.from_json(json))
        term
      end
    end)
  end

  defp answers(terms) do
    terms = List.to_tuple(terms)
    &(&1 < tuple_size(terms) and holds?(elem(terms, &1), &2, &3))
  end

  defp holds?(term, level, ctx) do
    dimension = ctx[:dimension] || Dimension.current()

    entities =
      for {name, view} <- [
            {"this", ctx.this},
            {"attacker", ctx.attacker},
            {"direct_attacker", ctx.direct}
          ],
          who = view && view[:who],
          into: %{},
          do: {name, Map.put(who, :dimension, dimension)}

    # `Enchantment`'s contexts are where the entity is that is enchanted or struck.
    at = entities["this"] || entities["attacker"]

    context =
      [
        origin: ctx[:origin] || (at && Context.position(at)),
        tool: ctx[:stack],
        block_state: ctx[:block_state],
        enchantment_active: ctx[:active],
        source: ctx.damage && source(ctx.damage, entities)
      ]
      |> Enum.reject(&(elem(&1, 1) == nil))
      |> Map.new()
      |> Map.merge(%{dimension: dimension, entities: entities, enchantment_level: level})

    random = {:legacy, JavaRandom.new(:rand.uniform(1 <<< 48) - 1)}

    case LootData.evaluate(random, fn -> Conditions.test?(term, context) end) do
      {:ok, holds, _random} -> holds
      _ -> false
    end
  end

  defp source({id, direct?}, entities) do
    type = DamageTypes.type(id)

    %{
      type: DamageTypes.name(type),
      tags: DamageTypes.tags(type),
      direct: entities["direct_attacker"],
      source: entities["attacker"],
      is_direct: direct?
    }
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
