defmodule Valimc.Protocol.RegistryFormats do
  @moduledoc """
  The forms of the elements of registries a client is told of
  (`RegistryDataLoader.SYNCHRONIZED_REGISTRIES`, VMC-008c1).

  `read/3` gives a file's JSON as the tag vanilla's codec writes of it, which is what a
  client without the pack is sent; one that a client could not read either is refused,
  as such a client leaves the server. `network/2` leaves out what only the server uses.
  """
  import Valimc.Protocol.RegistryFormats.Reader
  alias Valimc.Data.Facts
  alias Valimc.Protocol.RegistryFormats.{Blocks, Dialog, Enchantment, Environment}

  @sounds %{
    "wolf_sound_variant" => ~w(ambient death growl hurt pant whine step),
    "pig_sound_variant" => ~w(ambient hurt death step eat),
    "cat_sound_variant" =>
      ~w(ambient stray_ambient hiss hurt death eat beg_for_food purr purreow),
    "chicken_sound_variant" => ~w(ambient hurt death step)
  }
  @models %{
    "pig_variant" => ~w(normal cold),
    "cow_variant" => ~w(normal cold warm),
    "chicken_variant" => ~w(normal cold),
    "zombie_nautilus_variant" => ~w(normal warm)
  }
  @registries ~w(chat_type trim_pattern trim_material wolf_variant frog_variant cat_variant
                 cow_sound_variant painting_variant sulfur_cube_archetype damage_type
                 banner_pattern enchantment jukebox_song instrument test_environment test_instance
                 decorated_pot_pattern world_clock timeline dimension_type dialog block_transformer
                 dispense_behavior block_sound_set
                 worldgen/block_state_provider worldgen/biome) ++
                Map.keys(@sounds) ++ Map.keys(@models)
  @selected ~w(minecraft:wolf_variant minecraft:pig_variant minecraft:frog_variant
               minecraft:cat_variant minecraft:cow_variant minecraft:chicken_variant
               minecraft:zombie_nautilus_variant)
  @no {:byte, 0}
  @yes {:byte, 1}

  @doc "The registries whose elements `read/2` knows."
  def registries, do: Enum.map(@registries, &("minecraft:" <> &1))

  @doc "Whether `registry` may not be empty (`RegistryValidator.nonEmpty`)."
  def filled?(registry),
    do: String.ends_with?(registry, "_variant")

  @doc """
  `{:ok, tag}` of an element's decoded JSON, or `{:error, reason}`. `requirement` tells of
  what an enchantment's effect, or a sulfur cube archetype's, asks whether it may
  (`RegistryFormats.Enchantment`).
  """
  def read(registry, json, requirement \\ fn _asked, _condition -> :ok end)

  def read("minecraft:enchantment", json, requirement) do
    {:ok, Enchantment.read(json, requirement)}
  catch
    {:refused, reason} -> {:error, reason}
  end

  def read("minecraft:sulfur_cube_archetype", json, requirement) do
    {:ok, archetype(json, requirement)}
  catch
    {:refused, reason} -> {:error, reason}
  end

  def read("minecraft:" <> registry, json, _requirement) do
    {:ok, element(registry, json)}
  catch
    {:refused, reason} -> {:error, reason}
  end

  @doc "What clients are sent of an element."
  def network(registry, {:compound, fields}) when registry in @selected,
    do: {:compound, Map.delete(fields, "spawn_conditions")}

  def network("minecraft:timeline", {:compound, fields}),
    do: {:compound, Environment.synced(fields, "tracks")}

  def network("minecraft:worldgen/biome", {:compound, fields}) do
    {:compound, fields |> Map.drop(~w(carvers features)) |> Environment.synced("attributes")}
  end

  def network("minecraft:dimension_type", {:compound, fields}),
    do: {:compound, Environment.synced(fields, "attributes")}

  def network(_registry, tag), do: tag

  @doc "Vanilla's elements of a registry that `together/2` looks at."
  def vanilla("minecraft:timeline"), do: Facts.read!("registry/environment.json")["timelines"]
  def vanilla(_registry), do: %{}

  @doc """
  What the elements of a registry are refused for together: `[{name, reason}]` of `facts`,
  all there are by name.
  """
  def together("minecraft:timeline", facts) do
    for {name, marker, clock} <- Valimc.Data.Environment.marked_twice(facts),
        do: {name, "#{marker} was defined multiple times in #{clock}"}
  end

  def together(_registry, _facts), do: []

  # ## Time and place

  # `WorldClock` has no fields.
  defp element("world_clock", json), do: object(json, [])
  defp element("timeline", json), do: Environment.timeline(json)
  defp element("dimension_type", json), do: Environment.dimension_type(json)

  defp element("worldgen/biome", json) do
    effects =
      &object(&1, [
        {"water_color", :required, fn json -> Environment.rgb(json) end},
        {"foliage_color", :optional, fn json -> Environment.rgb(json) end},
        {"dry_foliage_color", :optional, fn json -> Environment.rgb(json) end},
        {"grass_color", :optional, fn json -> Environment.rgb(json) end},
        {"grass_color_modifier", {:default, {:string, "none"}},
         fn json -> one_of(json, ~w(none dark_forest swamp)) end}
      ])

    object(json, [
      {"has_precipitation", :required, &flag/1},
      {"temperature", :required, &float/1},
      {"temperature_modifier", {:default, {:string, "none"}}, &one_of(&1, ~w(none frozen))},
      {"downfall", :required, &float/1},
      {"attributes", {:default, {:compound, %{}}}, &Environment.attributes(&1, :positional)},
      {"effects", :required, effects},
      {"carvers", :required, &generated(&1, "minecraft:worldgen/carver")},
      {"features", :required,
       &some(&1, fn step ->
         # Alone a feature stands in a list, unlike a carver.
         if match?("#" <> _, step) or is_list(step),
           do: generated(step, "minecraft:worldgen/placed_feature"),
           else: refuse("Not a json array: #{inspect(step)}")
       end)}
    ])
  end

  # ## Dialogs and blocks

  defp element("dialog", json), do: Dialog.read(json)
  defp element("worldgen/block_state_provider", json), do: Blocks.direct(json)

  # `BlockTransformer.BlockTransformData`
  defp element("block_transformer", json) do
    if is_list(json) and length(json) not in 1..200,
      do: refuse("A block transformer has 1 to 200 entries: #{length(json)}")

    list(json, fn entry ->
      object(entry, [
        {"block_state_provider", :required, &Blocks.provider/1},
        {"sound", :optional, &sound/1},
        {"particle", {:default, {:string, "none"}}, &one_of(&1, ~w(none scrape wax_on wax_off))},
        {"disallowed_faces", {:default, {:list, {:end, []}}},
         &list(&1, fn face -> one_of(face, ~w(down up north south west east)) end)},
        {"loot", :optional, &id/1},
        {"drop_strategy", {:default, {:string, "from_middle"}},
         &one_of(&1, ~w(clicked_face from_middle))},
        {"update_from_neighbors", {:default, @yes}, &flag/1},
        {"transform_type", {:default, {:string, "single_block"}},
         &one_of(&1, ~w(single_block copper_chest))},
        {"consume_on_use", {:default, @yes}, &flag/1},
        {"item_damage_per_use", {:default, {:int, 0}}, &natural/1}
      ])
    end)
  end

  # `DispenseBehavior.LIST_CODEC`
  @dispensed ~w(brush_armadillo charge_respawn_anchor convert_to_mud drop_item empty_bucket equip
                equip_chest equip_sulfur_cube fill_bottle fill_bucket grow_plant ignite
                insert_into_container place_armor_stand place_block place_boat place_minecart
                shear spawn_golem_from_carved_pumpkin spawn_mob spawn_tnt
                spawn_wither_from_wither_skeleton_skull)
  defp element("dispense_behavior", json) do
    list(json, fn behaviour ->
      case type(behaviour) do
        "shoot_projectile" ->
          fields =
            take(behaviour, [
              {"offset", :required, &vector/1},
              {"scale", :required, &double/1},
              {"uncertainty", :required, &float_in(&1, 0.0, 128.0)},
              {"power", :required, &float_in(&1, 0.0, 128.0)},
              {"sound", :optional,
               &object(&1, [
                 {"sound", :required, fn sound -> sound(sound) end},
                 {"volume", :required, fn volume -> float_provider(volume) end},
                 {"pitch", :required, fn pitch -> float_provider(pitch) end}
               ])}
            ])

          typed("shoot_projectile", fields)

        "transform_block" ->
          read =
            &holder(&1, "minecraft:block_transformer", fn own ->
              element("block_transformer", own)
            end)

          typed("transform_block", take(behaviour, [{"transformer", :required, read}]))

        plain when plain in @dispensed ->
          typed(plain, %{})

        other ->
          refuse("Unknown registry key in minecraft:dispense_behavior_type: minecraft:#{other}")
      end
    end)
  end

  # `BlockSoundSet`
  defp element("block_sound_set", json) do
    sounds =
      for kind <- ~w(break step place hit fall), do: {kind <> "_sound", :optional, &sound/1}

    object(json, [
      {"volume", {:default, float(1.0)}, &float_in(&1, 1.0e-5, 10.0)},
      {"pitch", {:default, float(1.0)}, &float_in(&1, 1.0e-5, 2.0)} | sounds
    ])
  end

  # ## Animals

  defp element(registry, json) when is_map_key(@sounds, registry) do
    sounds = &sounds(&1, @sounds[registry])
    object(json, [{"adult_sounds", :required, sounds}, {"baby_sounds", :required, sounds}])
  end

  defp element("cow_sound_variant", json), do: sounds(json, ~w(ambient hurt death step))

  defp element("wolf_variant", json) do
    assets =
      &object(&1, for(mood <- ~w(wild tame angry), do: {mood, :required, fn id -> id(id) end}))

    object(json, [
      {"assets", :required, assets},
      {"baby_assets", :required, assets},
      {"spawn_conditions", :required, &selectors/1}
    ])
  end

  defp element("frog_variant", json) do
    object(json, [
      {"asset_id", :required, &id/1},
      {"spawn_conditions", :required, &selectors/1}
    ])
  end

  defp element("cat_variant", json) do
    object(json, [
      {"asset_id", :required, &id/1},
      {"baby_asset_id", :required, &id/1},
      {"spawn_conditions", :required, &selectors/1}
    ])
  end

  defp element(registry, json) when is_map_key(@models, registry) do
    baby =
      if registry == "zombie_nautilus_variant",
        do: [],
        else: [{"baby_asset_id", :required, &id/1}]

    object(
      json,
      [
        {"model", {:default, {:string, "normal"}}, &one_of(&1, @models[registry])},
        {"asset_id", :required, &id/1},
        {"spawn_conditions", :required, &selectors/1}
      ] ++ baby
    )
  end

  # ## Things

  defp element("painting_variant", json) do
    object(json, [
      {"width", :required, &int(&1, 1..16)},
      {"height", :required, &int(&1, 1..16)},
      {"asset_id", :required, &id/1},
      {"title", :optional, &text/1},
      {"author", :optional, &text/1}
    ])
  end

  defp element("jukebox_song", json) do
    object(json, [
      {"sound_event", :required, &sound/1},
      {"description", :required, &text/1},
      {"length_in_seconds", :required, &positive_float/1},
      {"comparator_output", :required, &int(&1, 0..15)}
    ])
  end

  defp element("instrument", json) do
    object(json, [
      {"sound_event", :required, &sound/1},
      {"use_duration", :required, &natural_float/1},
      {"range", :required, &positive_float/1},
      {"durability_damage", {:default, {:int, 0}}, &natural/1},
      {"description", :required, &text/1}
    ])
  end

  defp element("trim_pattern", json) do
    object(json, [
      {"asset_id", :required, &id/1},
      {"description", :required, &text/1},
      {"decal", {:always, @no}, &flag/1}
    ])
  end

  defp element("trim_material", json),
    do: object(json, [{"palette_id", :required, &id/1}, {"description", :required, &text/1}])

  defp element("banner_pattern", json),
    do: object(json, [{"asset_id", :required, &id/1}, {"translation_key", :required, &string/1}])

  defp element("decorated_pot_pattern", json), do: object(json, [{"asset_id", :required, &id/1}])

  # ## Rules

  defp element("damage_type", json) do
    object(json, [
      {"message_id", :required, &string/1},
      {"scaling", :required, &one_of(&1, ~w(never when_caused_by_living_non_player always))},
      {"exhaustion", :required, &float/1},
      {"effects", {:default, {:string, "hurt"}},
       &one_of(&1, ~w(hurt thorns drowning burning poking freezing))},
      {"death_message_type", {:default, {:string, "default"}},
       &one_of(&1, ~w(default fall_variants intentional_game_design))}
    ])
  end

  defp element("chat_type", json) do
    decoration =
      &object(&1, [
        {"translation_key", :required, fn key -> string(key) end},
        {"parameters", :required,
         fn list -> list(list, fn name -> one_of(name, ~w(sender target content)) end) end},
        {"style", {:default, {:compound, %{}}}, fn style -> style(style) end}
      ])

    object(json, [{"chat", :required, decoration}, {"narration", :required, decoration}])
  end

  # ## Tests (`/test`)

  defp element("test_instance", json) do
    data =
      take(json, [
        {"environment", :required,
         &holder(&1, "minecraft:test_environment", fn json ->
           element("test_environment", json)
         end)},
        {"dimension", {:default, {:string, "minecraft:overworld"}}, &id/1},
        {"structure", :required, &id/1},
        {"max_ticks", :required, &positive/1},
        {"setup_ticks", {:default, {:int, 0}}, &natural/1},
        {"required", {:default, @yes}, &flag/1},
        {"rotation", {:default, {:string, "none"}},
         &one_of(&1, ~w(none clockwise_90 180 counterclockwise_90))},
        {"manual_only", {:default, @no}, &flag/1},
        {"max_attempts", {:default, {:int, 1}}, &positive/1},
        {"required_successes", {:default, {:int, 1}}, &positive/1},
        {"sky_access", {:default, @no}, &flag/1},
        {"padding", {:default, {:int, 0}}, &int(&1, 0..128)}
      ])

    case type(json) do
      "block_based" ->
        typed("block_based", data)

      "function" ->
        typed("function", Map.merge(data, take(json, [{"function", :required, &id/1}])))

      other ->
        refuse("Unknown registry key in minecraft:test_instance_type: minecraft:#{other}")
    end
  end

  defp element("test_environment", json) do
    type = type(json)
    typed(type, take(json, environment(type)))
  end

  # What world generation places, by name: it knows what is there and reads what is
  # written in place itself, from vanilla's own reading of the same files. Of a list vanilla
  # leaves out what it cannot read.
  defp generated("#" <> _ = tag, registry), do: holders(tag, registry)
  defp generated(name, registry) when is_binary(name), do: held(name, registry)

  defp generated(names, registry) do
    some(names, fn
      %{} -> {:string, "written in place"}
      name -> held(name, registry)
    end)
  end

  defp environment("all_of") do
    [
      {"definitions", :required,
       &list(&1, fn one ->
         holder(one, "minecraft:test_environment", fn json ->
           element("test_environment", json)
         end)
       end)}
    ]
  end

  defp environment("clock_time"),
    do: [
      {"clock", :required, &held(&1, "minecraft:world_clock")},
      {"time", :required, &natural/1}
    ]

  defp environment("difficulty"),
    do: [{"difficulty", :required, &one_of(&1, ~w(peaceful easy normal hard))}]

  defp environment("function"),
    do: [{"setup", :optional, &id/1}, {"teardown", :optional, &id/1}]

  defp environment("game_rules"),
    do: [{"rules", :required, &rules/1}]

  defp environment("timeline_attributes"),
    do: [{"timelines", :required, &list(&1, fn id -> held(id, "minecraft:timeline") end)}]

  defp environment("weather"),
    do: [{"weather", :required, &one_of(&1, ~w(clear rain thunder))}]

  defp environment(other),
    do:
      refuse(
        "Unknown registry key in minecraft:test_environment_definition_type: minecraft:#{other}"
      )

  # `GameRuleMap`: each rule's own kind of value.
  defp rules(json) do
    known = Map.new(Facts.read!("commands/facts.json")["game_rules"], &{&1["id"], &1})
    {:compound, rules} = map(json, &id/1, & &1)

    {:compound,
     Map.new(rules, fn {id, value} ->
       case known[String.replace_prefix(id, "minecraft:", "")] do
         %{"type" => "bool"} -> {id, flag(value)}
         %{"min" => min} = rule -> {id, int(value, min..(rule["max"] || 2_147_483_647))}
         nil -> refuse("Unknown registry key in minecraft:game_rule: #{id}")
       end
     end)}
  end

  # ## Parts

  # `SulfurCubeArchetype`.
  defp archetype(json, requirement) do
    object(json, [
      {"items", :required, &holders(&1, "minecraft:item")},
      {"attribute_modifiers", :required, &list(&1, fn entry -> modifier(entry) end)},
      {"buoyant", {:default, @no}, &flag/1},
      {"explosion", :optional,
       &object(&1, [
         {"power", :required, fn n -> natural(n) end},
         {"causes_fire", :required, fn n -> flag(n) end},
         {"fuse", :required, fn n -> positive(n) end}
       ])},
      {"contact_damage", :optional,
       &object(&1, [
         {"damage_type", :required, fn id -> held(id, "minecraft:damage_type") end},
         {"amount", :required, fn n -> float_provider(n, 0.0) end},
         {"attribute_to_source", :required, fn n -> flag(n) end}
       ])},
      {"knockback_modifiers", :required,
       &object(
         &1,
         for(
           way <- ~w(horizontal_power vertical_power),
           do: {way, :required, fn n -> float(n) end}
         )
       )},
      {"sound_settings", :required,
       &object(&1, [
         {"hit_sound", :optional, fn id -> sound(id) end},
         {"push_sound", :optional, fn id -> sound(id) end},
         {"push_sound_impulse_threshold", :required, fn n -> float(n) end},
         {"push_sound_cooldown", :required, fn n -> float(n) end}
       ])},
      {"location_based_effects", {:default, list([], & &1)},
       &Enchantment.location_effects(&1, requirement)}
    ])
  end

  defp sounds(json, names),
    do: object(json, for(name <- names, do: {name <> "_sound", :optional, &sound/1}))

  # `AttributeEntry`: the attribute beside its modifier's fields.
  defp modifier(json) do
    object(json, [
      {"attribute", :required, &held(&1, "minecraft:attribute")},
      {"id", :required, &id/1},
      {"amount", :required, &double/1},
      {"operation", :required,
       &one_of(&1, ~w(add_value add_multiplied_base add_multiplied_total))}
    ])
  end

  # `SpawnPrioritySelectors`: when a mob that spawns may be this variant.
  defp selectors(json) do
    list(json, fn selector ->
      object(selector, [
        {"condition", :optional, &condition/1},
        {"priority", :required, &int/1}
      ])
    end)
  end

  defp condition(json) do
    {field, read} =
      case type(json) do
        "biome" ->
          {"biomes", &holders(&1, "minecraft:worldgen/biome")}

        "structure" ->
          {"structures", &holders(&1, "minecraft:worldgen/structure")}

        "moon_brightness" ->
          {"range", &range/1}

        other ->
          refuse("Unknown registry key in minecraft:spawn_condition_type: minecraft:#{other}")
      end

    typed(type(json), take(json, [{field, :required, read}]))
  end
end
