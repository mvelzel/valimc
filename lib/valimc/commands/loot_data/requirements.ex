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
  alias Valimc.Commands.LootData.{Conditions, Context, Validation}
  alias Valimc.Data.{EnchantmentParts, JavaRandom, Tags}
  alias Valimc.Living.Enchant
  alias Valimc.{Native, Text}
  alias Valimc.Protocol.DamageTypes
  alias Valimc.World.Dimension

  @contexts %{
    damage: "minecraft:enchanted_damage",
    item: "minecraft:enchanted_item",
    location: "minecraft:enchanted_location",
    entity: "minecraft:enchanted_entity",
    block: "minecraft:hit_block"
  }

  @doc "`:ok` for a condition an effect may have that is asked `asked`, or `{:error, reason}`."
  def check(asked, json) do
    with {:ok, term} <- LootData.read(:predicate, Text.from_json(json)) do
      case LootData.names(term) == [] && Validation.problems(:predicate, term, @contexts[asked]) do
        false -> {:error, "References not allowed"}
        [] -> :ok
        [problem | _] -> {:error, problem}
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
end
