defmodule Valimc.Commands.LootData.Validation do
  @moduledoc """
  Whether what loot data asks for is known where it is used (`Validatable`): a command's
  argument has a context (`priv/commands/facts.json`), as has each effect of an
  enchantment, and names what there is in it.

  A condition that asks for more is false there, and what stands behind it is not looked
  at. Everything else that asks for more is a problem.
  """
  alias Valimc.Commands.{Facts, LootData}
  alias Valimc.Data.Environment

  @targets %{
    "this" => "this_entity",
    "attacker" => "attacking_entity",
    "direct_attacker" => "direct_attacking_entity",
    "attacking_player" => "last_damage_player"
  }

  @doc "What is wrong with `term` of `kind` in `context`, in words; none for what is right."
  def problems(kind, term, context),
    do: kind |> whole(term, {Facts.context(context), []}) |> List.flatten() |> Enum.uniq()

  # An element, one that is named, or none.
  defp whole(_kind, nil, _known), do: []

  defp whole(kind, {:ref, _, id} = name, known) do
    case LootData.find(kind, id) do
      {:ok, term} -> inside(name, known, &whole(kind, term, &1))
      # A table that only Rust knows, or one that is refused where it is read.
      _ -> []
    end
  end

  defp whole(:predicate, term, known), do: condition(term, known)
  defp whole(:modifier, term, known), do: modifier(term, known)
  defp whole(:table, term, known), do: table(term, known)
  defp whole(:slot_source, term, known), do: slots(term, known)
  defp whole(number, term, known) when number in [:int, :float], do: number(term, known)

  # A list of them, or a tag.
  defp all(kind, {:tagged, _, _} = name, known),
    do: inside(name, known, &all(kind, LootData.elements(name), &1))

  defp all(kind, terms, known), do: Enum.map(terms, &whole(kind, &1, known))

  defp inside({_, _, id} = name, {allowed, above}, fun) do
    if name in above, do: ["#{id} is recursively called"], else: fun.({allowed, [name | above]})
  end

  defp asks(params, {allowed, _above}) do
    case Enum.reject(List.wrap(params), &(&1 in allowed)) do
      [] ->
        []

      missing ->
        [
          "Parameters [#{Enum.map_join(missing, ", ", &"<parameter minecraft:#{&1}>")}] are not provided in this context"
        ]
    end
  end

  # What is behind `condition`, only if that may hold.
  defp behind(nil, _known, fun), do: fun.()

  defp behind(condition, known, fun) do
    [
      whole(:predicate, condition, known),
      if(constant(condition, known) != false, do: fun.(), else: [])
    ]
  end

  # ## Conditions

  defp condition({:not, term}, known), do: whole(:predicate, term, known)

  defp condition({kind, terms}, known) when kind in ["any_of", "all_of"],
    do: all(:predicate, terms, known)

  defp condition({:scores, _, scores}, known),
    do: Enum.map(scores, fn {_, range} -> range(:int, range, known) end)

  defp condition({:time, _, _, range}, known), do: range(:int, range, known)

  defp condition({kind, value, range}, known) when kind in [:int, :float],
    do: [whole(kind, value, known), range(kind, range, known)]

  defp condition(_term, _known), do: []

  defp range(kind, {:between, min, max}, known),
    do: [whole(kind, min, known), whole(kind, max, known)]

  defp range(kind, {:exactly, number}, known), do: whole(kind, number, known)

  # `constantValue`: what a condition always is in a context, or nil.
  defp constant({:ref, _, id}, known) do
    case LootData.find(:predicate, id) do
      {:ok, term} -> constant(term, known)
      _ -> nil
    end
  end

  defp constant({:not, term}, known) do
    value = constant(term, known)
    if value != nil, do: not value
  end

  defp constant({"any_of", terms}, known), do: together(terms, known, true)
  defp constant({"all_of", terms}, known), do: together(terms, known, false)
  defp constant({:entity, target, _}, known), do: needs(entity(target), known)
  defp constant({:scores, target, _}, known), do: needs(entity(target), known)
  defp constant({:tool, _}, known), do: needs("tool", known)
  defp constant({:source, _}, known), do: needs(["origin", "damage_source"], known)
  defp constant({:place, _, _}, known), do: needs("origin", known)
  defp constant({:enchantment_active, _}, known), do: needs("enchantment_active", known)
  defp constant(:killed_by_player, known), do: needs("last_damage_player", known)
  defp constant({:attribute, name, _}, known), do: needs(attribute(name), known)

  defp constant({:block, {_, _, nil, []}}, known), do: needs("block_state", known)
  defp constant({:block, _}, known), do: needs(["block_state", "block_entity"], known)

  defp constant(:survives_explosion, {allowed, _}),
    do: if("explosion_radius" not in allowed, do: true)

  defp constant(_term, _known), do: nil

  # `end?` is what one of them is that settles it.
  defp together(terms, known, end?) do
    values = terms |> LootData.elements() |> Enum.map(&constant(&1, known))

    cond do
      end? in values -> end?
      nil in values -> nil
      true -> not end?
    end
  end

  defp needs(params, known), do: if(asks(params, known) != [], do: false)

  defp attribute(name),
    do: if(Environment.attribute(name)["positional"], do: ["origin"], else: [])

  # ## Numbers

  defp number({:attribute, name}, known), do: asks(attribute(name), known)
  defp number({:enchantment_level, _}, known), do: asks("enchantment_level", known)
  defp number({:from_float, input}, known), do: whole(:float, input, known)
  defp number({:from_int, input}, known), do: whole(:int, input, known)
  defp number({:storage, _, _, fallback}, known), do: number_in(fallback, known)

  defp number({:score, holder, _, fallback}, known) do
    held = with {:context, target} <- holder, do: asks(entity(target), known), else: (_ -> [])
    [held, number_in(fallback, known)]
  end

  # `ConditionalProvider`, which has a value for each side.
  defp number({:cases, [{condition, value}], default}, known) do
    constant = constant(condition, known)

    [
      whole(:predicate, condition, known),
      if(constant != false, do: number_in(value, known), else: []),
      if(constant != true, do: number_in(default, known), else: [])
    ]
  end

  defp number({:cases, cases, default}, known) do
    [
      number_in(default, known)
      | for(
          {condition, value} <- cases,
          do: behind(condition, known, fn -> number_in(value, known) end)
        )
    ]
  end

  defp number({:weighted, choices, _}, known),
    do: Enum.map(choices, fn {value, _} -> number_in(value, known) end)

  defp number({:binomial, n, p}, known), do: [whole(:int, n, known), whole(:float, p, known)]
  defp number({_kind, left, right}, known), do: [number_in(left, known), number_in(right, known)]

  defp number({_kind, inputs}, known) when is_list(inputs),
    do: Enum.map(inputs, &number_in(&1, known))

  defp number({_kind, {:tagged, kind, _} = inputs}, known), do: all(kind, inputs, known)
  defp number({_kind, input}, known), do: number_in(input, known)
  defp number(_value, _known), do: []

  # A number of the kind of the one it is in, which only its name tells.
  defp number_in({:ref, kind, _} = name, known), do: whole(kind, name, known)
  defp number_in(term, known), do: number(term, known)

  # ## Slot sources

  defp slots({:group, terms}, known), do: all(:slot_source, terms, known)
  defp slots({:range, holder, _}, known), do: asks(entity(holder), known)
  defp slots({_kind, source, _}, known), do: whole(:slot_source, source, known)

  # ## Tables

  defp table(%{pools: pools, modifier: modifier}, known),
    do: [whole(:modifier, modifier, known) | Enum.map(pools, &pool(&1, known))]

  defp pool(pool, known) do
    behind(pool.condition, known, fn ->
      [
        whole(:modifier, pool.modifier, known),
        whole(:int, pool.rolls, known),
        whole(:float, pool.bonus, known)
        | Enum.map(pool.entries, &entry(&1, known))
      ]
    end)
  end

  # What an entry holds is looked at whatever its condition, as is the modifier of any
  # that holds no other entries.
  defp entry({what, condition, modifier, _weight}, known) do
    own = fn -> whole(:modifier, modifier, known) end

    case what do
      {:children, _, children} ->
        [behind(condition, known, own) | Enum.map(children, &entry(&1, known))]

      _ ->
        [behind(condition, known, fn -> [] end), own.(), held(what, known)]
    end
  end

  defp held({:many, :table, tables, _}, known), do: all(:table, tables, known)
  defp held({:single, {:slots, source}}, known), do: whole(:slot_source, source, known)
  defp held(_what, _known), do: []

  # ## Modifiers

  defp modifier({kind, condition, arguments}, known),
    do: behind(condition, known, fn -> function(kind, arguments, known) end)

  defp function(:sequence, functions, known), do: all(:modifier, functions, known)

  defp function(:filtered, {_, pass, fail}, known),
    do: [whole(:modifier, pass, known), whole(:modifier, fail, known)]

  defp function(:modify_contents, {_, modifier}, known), do: whole(:modifier, modifier, known)
  defp function(:set_contents, {_, entries}, known), do: Enum.map(entries, &entry(&1, known))
  defp function(:set_count, {count, _}, known), do: whole(:int, count, known)
  defp function(:set_damage, {damage, _}, known), do: whole(:float, damage, known)
  defp function(:set_random_dyes, count, known), do: whole(:int, count, known)
  defp function(:set_ominous_bottle_amplifier, number, known), do: whole(:int, number, known)

  defp function(:limit_count, {min, max}, known),
    do: [whole(:int, min, known), whole(:int, max, known)]

  defp function(:enchant_with_levels, {levels, _, cost}, known),
    do: [cost(cost, known), whole(:int, levels, known)]

  defp function(:enchant_randomly, {_, _, cost}, known), do: cost(cost, known)

  defp function(:set_enchantments, {levels, _}, known),
    do: for({_, level} <- levels, do: whole(:int, level, known))

  defp function(:enchanted_count_increase, {_, count, _}, known),
    do: [asks("attacking_entity", known), whole(:float, count, known)]

  defp function(:set_attributes, {modifiers, _}, known),
    do: for({_, _, amount, _, _} <- modifiers, do: whole(:float, amount, known))

  defp function(:set_stew_effect, effects, known),
    do: for({_, duration} <- effects, do: whole(:int, duration, known))

  defp function(:set_custom_model_data, lists, known) do
    for {key, {numbers, _}} <- lists,
        kind = %{"floats" => :float, "colors" => :int}[key],
        number <- numbers,
        do: whole(kind, number, known)
  end

  defp function(:apply_bonus, _, known), do: asks("tool", known)
  defp function(:copy_state, _, known), do: asks("block_state", known)
  defp function(:exploration_map, _, known), do: asks("origin", known)
  defp function(:set_name, {_, target, _}, known), do: entity(target, known)
  defp function(:set_lore, {_, _, target}, known), do: entity(target, known)
  defp function(:fill_player_head, target, known), do: entity(target, known)
  defp function(:copy_name, target, known), do: asks(entity(target), known)
  defp function(:copy_components, {source, _, _}, known), do: asks(entity(source), known)

  defp function(:copy_custom_data, {{:context, target}, _}, known),
    do: asks(entity(target), known)

  defp function(_kind, _arguments, _known), do: []

  defp entity(nil, _known), do: []
  defp entity(target, known), do: asks(entity(target), known)
  # What the context calls an entity, or what else can be named where one is.
  defp entity(target), do: Map.get(@targets, target, target)

  defp cost(true, known), do: asks("additional_cost_component_allowed", known)
  defp cost(false, _known), do: []
end
