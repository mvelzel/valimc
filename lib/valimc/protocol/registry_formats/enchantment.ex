defmodule Valimc.Protocol.RegistryFormats.Enchantment do
  @moduledoc """
  An enchantment's form (`Enchantment.DIRECT_CODEC`, VMC-008c2): what it goes on, what it
  costs and its effects, each a component of its own.

  What an effect asks for is a loot condition. This context does not know those, so
  `Valimc.Protocol.RegistryFormats.read/3` is given what tells whether one is right: `:ok` or `{:error, reason}` for what is asked of
  and the condition.
  """
  import Valimc.Protocol.RegistryFormats.Reader
  alias Valimc.Protocol.RegistryFormats.{Blocks, Particle}
  alias Valimc.Text

  @slots ~w(any mainhand offhand hand feet legs chest head armor body saddle)
  @operations ~w(add_value add_multiplied_base add_multiplied_total)

  # The effects that change a number, and what of the world each may ask for.
  @values %{
    "damage_protection" => :damage,
    "damage" => :damage,
    "smash_damage_per_fallen_block" => :damage,
    "knockback" => :damage,
    "armor_effectiveness" => :damage,
    "item_damage" => :item,
    "ammo_use" => :item,
    "projectile_piercing" => :item,
    "block_experience" => :item,
    "repair_with_xp" => :item,
    "projectile_spread" => :entity,
    "projectile_count" => :entity,
    "trident_return_acceleration" => :entity,
    "fishing_time_reduction" => :entity,
    "fishing_luck_bonus" => :entity,
    "mob_experience" => :entity
  }
  @entities %{
    "post_piercing_attack" => :damage,
    "hit_block" => :block,
    "tick" => :entity,
    "projectile_spawned" => :entity
  }
  @sole ~w(crossbow_charge_time trident_spin_attack_strength)
  @flags ~w(prevent_equipment_drop prevent_armor_change)

  @doc "The tag of an enchantment; `requirement` reads a condition asked `:damage`, `:item`..."
  def read(json, requirement) do
    object(json, [
      {"description", :required, &text/1},
      {"supported_items", :required, &holders(&1, "minecraft:item")},
      {"primary_items", :optional, &holders(&1, "minecraft:item")},
      {"weight", :required, &int(&1, 1..1024)},
      {"max_level", :required, &int(&1, 1..255)},
      {"min_cost", :required, &cost/1},
      {"max_cost", :required, &cost/1},
      {"anvil_cost", :required, &natural/1},
      {"slots", :required, &list(&1, fn slot -> one_of(slot, @slots) end)},
      {"exclusive_set", {:default, list([], & &1)}, &holders(&1, "minecraft:enchantment")},
      {"effects", {:default, {:compound, %{}}}, &effects(&1, requirement)}
    ])
  end

  @doc "What an enchantment, or a sulfur cube archetype, does as its bearer comes to another block."
  def location_effects(json, requirement),
    do: conditional(json, &location_effect/1, :location, requirement)

  defp cost(json),
    do: object(json, [{"base", :required, &int/1}, {"per_level_above_first", :required, &int/1}])

  defp effects(json, requirement) do
    map(json, &id/1, & &1)
    |> then(fn {:compound, parts} ->
      {:compound,
       Map.new(parts, fn {name, json} ->
         {name, component(String.replace_prefix(name, "minecraft:", ""), json, requirement)}
       end)}
    end)
  end

  defp component(name, json, requirement) when is_map_key(@values, name),
    do: conditional(json, &value_effect/1, @values[name], requirement)

  defp component(name, json, requirement) when is_map_key(@entities, name),
    do: conditional(json, &entity_effect/1, @entities[name], requirement)

  defp component("location_changed", json, requirement),
    do: location_effects(json, requirement)

  defp component("damage_immunity", json, requirement),
    do: conditional(json, &object(&1, []), :damage, requirement)

  defp component("post_attack", json, requirement) do
    sides = &one_of(&1, ~w(attacker damaging_entity victim))

    conditional(json, &entity_effect/1, :damage, requirement, [
      {"enchanted", :required, sides},
      {"affected", :required, sides}
    ])
  end

  defp component("equipment_drops", json, requirement) do
    conditional(json, &value_effect/1, :damage, requirement, [
      {"enchanted", :required, &one_of(&1, ~w(attacker victim))}
    ])
  end

  defp component("attributes", json, _requirement), do: list(json, &attribute/1)
  defp component(name, json, _requirement) when name in @sole, do: value_effect(json)
  defp component(name, json, _requirement) when name in @flags, do: object(json, [])

  defp component("crossbow_charging_sounds", json, _requirement) do
    list(json, fn sounds ->
      object(sounds, for(part <- ~w(start mid end), do: {part, :optional, &sound/1}))
    end)
  end

  defp component("trident_sound", json, _requirement), do: list(json, &sound/1)

  defp component(name, _json, _requirement) do
    refuse(
      "Unknown registry key in minecraft:enchantment_effect_component_type: minecraft:#{name}"
    )
  end

  defp conditional(json, effect, asked, requirement, more \\ []) do
    list(json, fn entry ->
      object(
        entry,
        more ++
          [
            {"effect", :required, effect},
            {"requirements", :optional,
             fn condition ->
               with {:error, reason} <- requirement.(asked, condition), do: refuse(reason)
               condition(condition)
             end}
          ]
      )
    end)
  end

  # A condition as the tag its codec writes: a number stays one, and what is named by an
  # identifier has its namespace.
  defp condition(%{} = fields) do
    fields =
      with %{"type" => type, "predicate" => %{} = predicate}
           when type in ["entity_properties", "minecraft:entity_properties"] <- fields,
           do: %{fields | "predicate" => Map.new(predicate, fn {k, v} -> {named(k), v} end)}

    {:compound,
     for({key, value} <- fields, value != nil, into: %{}) do
       {key, if(key == "type", do: {:string, named(value)}, else: condition(value))}
     end}
  end

  defp condition(list) when is_list(list), do: list(list, &condition/1)
  defp condition(n) when is_integer(n) and n in -2_147_483_648..2_147_483_647, do: {:int, n}
  defp condition(n) when is_number(n), do: Valimc.Data.NBT.double(n * 1.0)
  defp condition(other), do: Text.from_json(other)

  defp named(name) when is_binary(name),
    do: if(String.contains?(name, ":"), do: name, else: "minecraft:" <> name)

  defp named(other), do: other

  # ## Values

  @doc "`LevelBasedValue`: a number, or one that goes by the level."
  def level(json) when is_number(json), do: float(json)

  def level(json) do
    of = &take(json, for(key <- &1, do: {key, :required, fn n -> level(n) end}))
    floats = &take(json, for(key <- &1, do: {key, :required, fn n -> float(n) end}))
    kind = type(json)

    fields =
      case kind do
        "clamped" ->
          range = floats.(~w(min max))

          if number(range["max"]) <= number(range["min"]),
            do:
              refuse(
                "Max must be larger than min, min: #{number(range["min"])}, max: #{number(range["max"])}"
              )

          Map.merge(of.(["value"]), range)

        "fraction" ->
          of.(~w(numerator denominator))

        "levels_squared" ->
          floats.(["added"])

        "linear" ->
          floats.(~w(base per_level_above_first))

        "exponent" ->
          of.(~w(base power))

        "lookup" ->
          values = take(json, [{"values", :required, &list(&1, fn n -> float(n) end)}])
          Map.merge(values, of.(["fallback"]))

        other ->
          unknown("level_based_value", other)
      end

    typed(kind, fields)
  end

  defp value_effect(json) do
    of = &take(json, for(key <- &1, do: {key, :required, fn n -> level(n) end}))
    kind = type(json)

    fields =
      case kind do
        kind when kind in ~w(add set) -> of.(["value"])
        "multiply" -> of.(["factor"])
        "remove_binomial" -> of.(["chance"])
        "exponential" -> of.(~w(base exponent))
        "all_of" -> take(json, [{"effects", :required, &list(&1, fn e -> value_effect(e) end)}])
        other -> unknown("value_effect", other)
      end

    typed(kind, fields)
  end

  # ## What happens

  defp entity_effect(json), do: effect(json, &entity_effect/1, "entity_effect")

  defp location_effect(json) do
    if type(json) == "attribute" do
      {:compound, fields} = attribute(json)
      typed("attribute", fields)
    else
      effect(json, &location_effect/1, "location_based_effect")
    end
  end

  defp attribute(json) do
    object(json, [
      {"id", :required, &id/1},
      {"attribute", :required, &held(&1, "minecraft:attribute")},
      {"amount", :required, &level/1},
      {"operation", :required, &one_of(&1, @operations)}
    ])
  end

  defp effect(json, inner, registry) do
    kind = type(json)

    case fields(kind) do
      nil when kind == "all_of" ->
        typed(kind, take(json, [{"effects", :required, &list(&1, inner)}]))

      nil ->
        unknown(registry, kind)

      fields ->
        typed(kind, take(json, fields))
    end
  end

  defp fields("apply_mob_effect") do
    [
      {"to_apply", :required, &holders(&1, "minecraft:mob_effect")}
      | for(
          key <- ~w(min_duration max_duration min_amplifier max_amplifier),
          do: {key, :required, &level/1}
        )
    ]
  end

  defp fields("damage_entity") do
    [
      {"min_damage", :required, &level/1},
      {"max_damage", :required, &level/1},
      {"damage_type", :required, &held(&1, "minecraft:damage_type")}
    ]
  end

  defp fields(kind) when kind in ~w(change_item_damage apply_exhaustion),
    do: [{"amount", :required, &level/1}]

  defp fields("ignite"), do: [{"duration", :required, &level/1}]

  defp fields("apply_impulse") do
    [
      {"direction", :required, &vector/1},
      {"coordinate_scale", :required, &vector/1},
      {"magnitude", :required, &level/1}
    ]
  end

  defp fields("play_sound") do
    [
      {"sound", :required, &compact(&1, fn one -> sound(one) end)},
      {"volume", :required, &float_provider(&1, 1.0e-5, 10.0)},
      {"pitch", :required, &float_provider(&1, 1.0e-5, 2.0)}
    ]
  end

  defp fields("explode") do
    [
      {"attribute_to_user", {:default, {:byte, 0}}, &flag/1},
      {"damage_type", :optional, &held(&1, "minecraft:damage_type")},
      {"knockback_multiplier", :optional, &level/1},
      {"immune_blocks", :optional, &holders(&1, "minecraft:block")},
      {"offset", {:default, vector([0, 0, 0])}, &vector/1},
      {"radius", :required, &level/1},
      {"create_fire", {:default, {:byte, 0}}, &flag/1},
      {"block_interaction", :required, &one_of(&1, ~w(none block mob tnt trigger))},
      {"small_particle", :required, &Particle.read/1},
      {"large_particle", :required, &Particle.read/1},
      {"block_particles", {:default, list([], & &1)}, &weighted(&1, burst())},
      {"sound", :required, &sound/1}
    ]
  end

  defp fields("summon_entity") do
    [
      {"entity", :required, &holders(&1, "minecraft:entity_type")},
      {"join_team", {:default, {:byte, 0}}, &flag/1}
    ]
  end

  defp fields("run_function"), do: [{"function", :required, &id/1}]

  defp fields("replace_block") do
    [
      {"offset", {:default, Blocks.offset([0, 0, 0])}, &Blocks.offset/1},
      {"predicate", :optional, &Blocks.predicate/1},
      {"block_state", :required, &Blocks.provider/1},
      {"trigger_game_event", :optional, &held(&1, "minecraft:game_event")}
    ]
  end

  defp fields("replace_disk") do
    [
      {"radius", :required, &level/1},
      {"height", :required, &level/1}
      | fields("replace_block")
    ]
  end

  defp fields("set_block_properties") do
    [
      {"properties", :required, &map(&1, fn key -> string(key) end, fn v -> string(v) end)},
      {"offset", {:default, Blocks.offset([0, 0, 0])}, &Blocks.offset/1},
      {"trigger_game_event", :optional, &held(&1, "minecraft:game_event")}
    ]
  end

  defp fields("spawn_particles") do
    [
      {"particle", :required, &Particle.read/1},
      {"horizontal_position", :required, &position/1},
      {"vertical_position", :required, &position/1},
      {"horizontal_velocity", :required, &velocity/1},
      {"vertical_velocity", :required, &velocity/1},
      {"speed", {:default, float(0)}, &float_provider/1}
    ]
  end

  defp fields(_kind), do: nil

  defp position(json) do
    {:compound, fields} =
      place =
      object(json, [
        {"type", :required, &one_of(&1, ~w(entity_position in_bounding_box))},
        {"offset", {:default, float(0)}, &float/1},
        {"scale", {:default, float(1)}, &positive_float/1}
      ])

    if fields["type"] == {:string, "entity_position"} and is_map_key(fields, "scale"),
      do: refuse("Cannot scale an entity position coordinate source"),
      else: place
  end

  defp velocity(json) do
    object(json, [
      {"movement_scale", {:default, float(0)}, &float/1},
      {"base", {:default, float(0)}, &float_provider/1}
    ])
  end

  defp burst do
    [
      {"particle", :required, &Particle.read/1},
      {"scaling", {:default, float(1)}, &float/1},
      {"speed", {:default, float(1)}, &float/1}
    ]
  end

  defp unknown(registry, name),
    do:
      refuse("Unknown registry key in minecraft:enchantment_#{registry}_type: minecraft:#{name}")
end
