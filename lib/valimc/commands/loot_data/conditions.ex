defmodule Valimc.Commands.LootData.Conditions do
  @moduledoc """
  Loot conditions (`LootItemConditions`), all of vanilla's but the one that asks for an
  environment attribute: `read/1` turns one into a test, `test?/2` asks it of a
  context (`Valimc.Commands.LootData.Context`).

  What the context does not know makes a condition false, as in vanilla.
  """
  import Valimc.Commands.LootData.Fields
  alias Valimc.Commands.LootData

  alias Valimc.Commands.LootData.{
    Context,
    Draws,
    Entities,
    Environment,
    Items,
    Numbers,
    Places,
    Registries
  }

  alias Valimc.Data.{Float32, NBT}
  alias Valimc.World.{Clock, Scoreboard}

  # ## Reading

  @doc "A condition or the name of one (`LootItemCondition.CODEC`)."
  def read(tag), do: holder!(tag, :predicate, &direct/1)

  @doc "A condition written out."
  def direct(tag) do
    {kind, fields} = typed!(tag)
    condition(kind, fields)
  end

  defp condition("inverted", fields), do: {:not, required!(fields, "term", &read/1)}

  defp condition(kind, fields) when kind in ~w(any_of all_of),
    do: {kind, required!(fields, "terms", &holders!(&1, :predicate, fn tag -> direct(tag) end))}

  defp condition("random_chance", fields),
    do: {:chance, required!(fields, "chance", &Numbers.read_float/1)}

  defp condition("random_chance_with_enchanted_bonus", fields) do
    plain = required!(fields, "unenchanted_chance", &float!/1)
    if not is_float(plain) or plain < 0 or plain > 1, do: refuse!("#{plain} is not within 0 to 1")

    {:enchanted_chance, plain, required!(fields, "enchanted_chance", &Numbers.read_level/1),
     required!(fields, "enchantment", &enchantment!/1)}
  end

  defp condition("table_bonus", fields) do
    chances = required!(fields, "chances", &list!(&1, fn tag -> float!(tag) end))
    if chances == [], do: refuse!("List must have contents")
    {:table_bonus, required!(fields, "enchantment", &enchantment!/1), chances}
  end

  defp condition("survives_explosion", _fields), do: :survives_explosion
  defp condition("killed_by_player", _fields), do: :killed_by_player

  defp condition("entity_properties", fields) do
    {:entity, required!(fields, "entity", &Context.entity!/1),
     optional!(fields, "predicate", nil, &Entities.read/1)}
  end

  defp condition("entity_scores", fields) do
    scores = fn tag ->
      for {name, range} <- fields!(tag),
          do: {name, Numbers.read_range(range, &Numbers.read_int/1)}
    end

    {:scores, required!(fields, "entity", &Context.entity!/1),
     required!(fields, "scores", scores)}
  end

  defp condition("match_block", fields), do: {:block, Places.block!(fields)}

  defp condition("match_tool", fields),
    do: {:tool, optional!(fields, "predicate", nil, &Items.read/1)}

  defp condition("damage_source_properties", fields),
    do: {:source, optional!(fields, "predicate", nil, &Entities.read_source/1)}

  defp condition("location_check", fields) do
    offset = for axis <- ~w(offsetX offsetY offsetZ), do: optional!(fields, axis, 0, &int!/1)
    {:place, List.to_tuple(offset), optional!(fields, "predicate", nil, &Places.read/1)}
  end

  defp condition("weather_check", fields) do
    {:weather, optional!(fields, "raining", nil, &flag!/1),
     optional!(fields, "thundering", nil, &flag!/1)}
  end

  defp condition("time_check", fields) do
    {:time, required!(fields, "clock", &Registries.name!(&1, "minecraft:world_clock")),
     optional!(fields, "period", nil, &period!/1),
     required!(fields, "value", &Numbers.read_range(&1, fn tag -> Numbers.read_int(tag) end))}
  end

  defp condition("int_value_check", fields) do
    {:int, required!(fields, "value", &Numbers.read_int/1),
     required!(fields, "test", &Numbers.read_range(&1, fn tag -> Numbers.read_int(tag) end))}
  end

  defp condition("float_value_check", fields) do
    {:float, required!(fields, "value", &Numbers.read_float/1),
     required!(fields, "test", &Numbers.read_range(&1, fn tag -> Numbers.read_float(tag) end))}
  end

  defp condition("enchantment_active_check", fields),
    do: {:enchantment_active, required!(fields, "active", &flag!/1)}

  defp condition("environment_attribute_check", fields) do
    name = required!(fields, "attribute", &Environment.attribute!/1)
    {:environment, name, required!(fields, "value", &Environment.value!(name, &1))}
  end

  defp condition(kind, _fields), do: refuse!("there is no condition #{kind}")

  # Vanilla divides by it, and fails for zero.
  defp period!(tag) do
    case NBT.to_integer(tag, 64) do
      nil -> refuse!("it is not a number")
      0 -> refuse!("it is zero")
      period -> period
    end
  end

  # ## Asking

  @doc "`LootItemCondition.test`"
  def test?({:ref, _, id}, context), do: :predicate |> LootData.fetch!(id) |> test?(context)
  def test?({:not, term}, context), do: not test?(term, context)

  def test?({"any_of", terms}, context),
    do: terms |> LootData.elements() |> Enum.any?(&test?(&1, context))

  def test?({"all_of", terms}, context),
    do: terms |> LootData.elements() |> Enum.all?(&test?(&1, context))

  def test?({:chance, chance}, context) do
    chance = Numbers.float(chance, context)
    Draws.float() < chance
  end

  def test?({:enchanted_chance, plain, enchanted, enchantment}, context) do
    attacker = Context.entity(context, "attacker")
    level = if attacker, do: Context.enchantment_level(attacker, enchantment), else: 0
    Draws.float() < if(level > 0, do: Numbers.level(enchanted, level), else: plain)
  end

  def test?({:table_bonus, enchantment, chances}, context) do
    level = Context.level(context[:tool], enchantment)
    Draws.float() < Enum.at(chances, min(level, length(chances) - 1))
  end

  def test?(:survives_explosion, context) do
    case context[:radius] do
      nil -> true
      radius -> Draws.float() <= Float32.round(1.0 / radius)
    end
  end

  def test?(:killed_by_player, context), do: Context.entity(context, "attacking_player") != nil
  def test?({:entity, _target, nil}, _context), do: true

  def test?({:entity, target, predicate}, context),
    do: Entities.passes?(predicate, Context.entity(context, target), context)

  def test?({:scores, target, scores}, context) do
    name = Context.score_name(context, target)

    name != nil and
      Enum.all?(scores, fn {objective, range} ->
        case Scoreboard.score(name, objective) do
          %{value: value} -> Numbers.within_int?(range, context, fn -> value end)
          _ -> false
        end
      end)
  end

  def test?({:block, block}, context) do
    context[:block_state] != nil and
      Places.block?(block, context.block_state, fn -> context[:block_entity] end)
  end

  def test?({:tool, predicate}, context) do
    is_map_key(context, :tool) and (predicate == nil or Items.passes?(predicate, context.tool))
  end

  def test?({:source, predicate}, context) do
    context[:source] != nil and context[:origin] != nil and
      (predicate == nil or Entities.source?(predicate, context.source, context))
  end

  def test?({:place, _offset, _predicate}, %{origin: nil}), do: false
  def test?({:place, _offset, nil}, context), do: is_map_key(context, :origin)

  def test?({:place, {dx, dy, dz}, predicate}, %{origin: {x, y, z}} = context),
    do: Places.match?(predicate, {x + dx, y + dy, z + dz}, context)

  def test?({:place, _, _}, _context), do: false

  def test?({:weather, raining, thundering}, context) do
    # Only the overworld has weather.
    weather = if context[:dimension] == :overworld, do: Clock.snapshot().weather, else: nil
    rains = weather != nil and weather.rain_level > 0.2
    thunders = weather != nil and weather.thunder_level * weather.rain_level > 0.9
    raining in [nil, rains] and thundering in [nil, thunders]
  end

  def test?({:time, clock, period, range}, context) do
    time = Clock.snapshot().clocks[clock].total_ticks
    <<time::signed-32>> = <<if(period, do: rem(time, period), else: time)::32>>
    Numbers.within_int?(range, context, fn -> time end)
  end

  def test?({:int, value, range}, context),
    do: Numbers.within_int?(range, context, fn -> Numbers.int(value, context) end)

  def test?({:float, value, range}, context),
    do: Numbers.within_float?(range, context, fn -> Numbers.float(value, context) end)

  def test?({:environment, name, value}, context),
    do: Environment.value(name, context) == value

  def test?({:enchantment_active, active}, context), do: context[:enchantment_active] == active
end
