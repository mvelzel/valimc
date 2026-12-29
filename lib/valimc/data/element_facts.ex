defmodule Valimc.Data.ElementFacts do
  @moduledoc """
  Generated facts that vanilla made out of the elements of its registries, for the
  registries in force (VMC-008c1): what a damage type hurts like, where a cat's variant
  spawns, how long a song is.

  `patch/3` gives `file` with a row for each element there is: vanilla's as its oracle
  wrote it, a pack's made of its form (`Valimc.Protocol.RegistryFormats`) the way that
  oracle makes it. `Valimc.Data.TagFacts` does what tags decide after it.
  """
  alias Valimc.Data.{BuiltinRegistries, Float32, Registries, TagFacts, Tags}

  @sound_set "minecraft:block_sound_set"

  @doc "The files that hold such rows."
  def files,
    do: ~w(loot/registries.json physics/block_transformers.json physics/dispensers.json
           physics/jukebox_songs.json protocol/instruments.json
           registry/ai_facts.json registry/animal_facts.json registry/biome_attributes.json registry/combat_facts.json
           registry/enchantments.json registry/environment.json registry/hanging_facts.json
           worldgen/biomes.json)

  @doc false
  def patch(file, facts, tags)

  def patch("physics/jukebox_songs.json", facts, tags) do
    list(facts, "songs", "name", tags, "minecraft:jukebox_song", fn name, song ->
      %{
        "name" => name,
        "length_ticks" => ceil(Float32.round(song["length_in_seconds"] * 20.0)),
        "comparator_output" => song["comparator_output"]
      }
    end)
  end

  def patch("registry/hanging_facts.json", facts, tags) do
    placeable = MapSet.new(Tags.ids(tags, "painting_variant", "placeable"))

    facts =
      list(facts, "paintings", "id", tags, "minecraft:painting_variant", fn name, painting ->
        %{"id" => name, "width" => painting["width"], "height" => painting["height"]}
      end)

    paintings =
      for {painting, id} <- Enum.with_index(facts["paintings"]),
          do: Map.put(painting, "placeable", id in placeable)

    %{facts | "paintings" => paintings}
  end

  def patch("protocol/instruments.json", facts, tags) do
    map(facts, "instruments", tags, "minecraft:instrument", fn instrument ->
      %{
        "sound" => Registries.sound(instrument["sound_event"]),
        "range" => instrument["range"],
        "ticks" => floor(Float32.round(instrument["use_duration"] * 20.0)),
        "damage" => instrument["durability_damage"] || 0
      }
    end)
  end

  # In the form of their files, here and there.
  def patch("registry/environment.json", facts, tags) do
    Enum.reduce(~w(timeline dimension_type), facts, fn registry, facts ->
      map(facts, registry <> "s", tags, "minecraft:" <> registry, & &1)
    end)
  end

  def patch("physics/block_transformers.json", facts, tags),
    do: map(facts, "transformers", tags, "minecraft:block_transformer", & &1)

  def patch("physics/dispensers.json", facts, tags),
    do: map(facts, "behaviours", tags, "minecraft:dispense_behavior", & &1)

  def patch("worldgen/biomes.json", facts, tags) do
    %{"biomes" => biomes} =
      map(%{"biomes" => facts}, "biomes", tags, "minecraft:worldgen/biome", fn biome ->
        named = fn set, registry ->
          for name <- List.wrap(set), one <- of(tags, registry, name), do: one
        end

        %{
          biome
          | "carvers" => named.(biome["carvers"], "minecraft:worldgen/carver"),
            "features" =>
              for(
                step <- biome["features"],
                do: named.(step, "minecraft:worldgen/placed_feature")
              )
        }
      end)

    biomes
  end

  def patch("registry/biome_attributes.json", facts, tags) do
    %{"biomes" => biomes} =
      map(
        %{"biomes" => facts},
        "biomes",
        tags,
        "minecraft:worldgen/biome",
        &(&1["attributes"] || %{})
      )

    biomes
  end

  # `DamageEffects`: what a player hurt by it sounds like.
  @hurt "minecraft:entity.player.hurt"
  @effects %{
    "hurt" => @hurt,
    "thorns" => @hurt,
    "drowning" => @hurt <> "_drown",
    "burning" => @hurt <> "_on_fire",
    "poking" => @hurt <> "_sweet_berry_bush",
    "freezing" => @hurt <> "_freeze"
  }

  def patch("registry/combat_facts.json", facts, tags) do
    facts =
      map(facts, "damage_types", tags, "minecraft:damage_type", fn type ->
        %{
          "message_id" => type["message_id"],
          "scaling" => type["scaling"],
          "sound" => @effects[type["effects"] || "hurt"],
          "exhaustion" => type["exhaustion"],
          "death_message_type" => type["death_message_type"] || "default"
        }
      end)

    Map.update!(facts, "sounds", &Map.merge(&1, Registries.own_sounds(tags)))
  end

  def patch("registry/animal_facts.json", facts, tags) do
    variants =
      Map.new(facts["variants"], fn {registry, _} = variants ->
        {registry,
         list(Map.new([variants]), registry, "name", tags, registry, &variant/2)[registry]}
      end)

    sounds =
      Map.new(facts["sound_variants"], fn {registry, _} = sounds ->
        {registry, map(Map.new([sounds]), registry, tags, registry, &voices/1)[registry]}
      end)

    %{facts | "variants" => variants, "sound_variants" => sounds}
  end

  def patch("registry/ai_facts.json", facts, tags) do
    cubes =
      list(
        facts["sulfur_cube_archetypes"],
        "archetypes",
        "name",
        tags,
        "minecraft:sulfur_cube_archetype",
        &archetype(&1, &2, tags)
      )

    sets = Registries.elements(tags, @sound_set)

    types =
      for [_, _, wood, _, _, liquid, crystal, _, name] = type <- facts["step_sounds"]["types"] do
        case sets do
          %{^name => %{facts: set}} ->
            [volume, pitch] = for key <- ~w(volume pitch), do: float_bits(set[key])

            [step, fall, place] =
              for kind <- ~w(step fall place), do: number(set[kind <> "_sound"], tags)

            [volume, pitch, wood, step, fall, liquid, crystal, place, name]

          _ ->
            type
        end
      end

    %{
      facts
      | "sulfur_cube_archetypes" => cubes,
        "step_sounds" => %{facts["step_sounds"] | "types" => types}
    }
  end

  # What an enchantment goes on and costs, and what goes with it.
  def patch("loot/registries.json", facts, tags) do
    list(facts, "enchantments", "id", tags, "minecraft:enchantment", fn name, enchantment ->
      sets =
        for {set, registry} <- [
              {"supported_items", "item"},
              {"primary_items", "item"},
              {"exclusive_set", "enchantment"}
            ],
            is_map_key(enchantment, set) or set == "exclusive_set",
            into: %{"id" => name},
            do: {set, members(tags, registry, enchantment[set] || [])}

      enchantment
      |> Map.take(~w(weight max_level anvil_cost min_cost max_cost))
      |> Map.merge(sets)
    end)
  end

  # What it does.
  def patch("registry/enchantments.json", facts, tags) do
    map(facts, "enchantments", tags, "minecraft:enchantment", fn enchantment ->
      %{
        "slots" => enchantment["slots"],
        "max_level" => enchantment["max_level"],
        "effects" => effects(enchantment["effects"] || %{}, tags)
      }
    end)
  end

  def patch(_file, facts, _tags), do: facts

  defp of(tags, registry, "#" <> tag), do: tags[registry][tag] || []
  defp of(_tags, _registry, name), do: [name]

  # ## Rows

  defp variant(name, variant) do
    selectors =
      for selector <- variant["spawn_conditions"] do
        condition =
          case selector["condition"] do
            nil -> %{"biomes" => nil}
            %{"type" => "minecraft:biome", "biomes" => set} -> %{"biomes" => set(set)}
            %{"type" => "minecraft:structure", "structures" => set} -> %{"structures" => set(set)}
            %{"range" => %{} = range} -> %{"moon" => [range["min"], range["max"]]}
            %{"range" => exactly} -> %{"moon" => [exactly, exactly]}
          end

        Map.put(condition, "priority", selector["priority"])
      end

    %{"name" => name, "selectors" => selectors}
  end

  # The sets that an enchantment's effect draws one of, as their members.
  @drawn %{
    "minecraft:apply_mob_effect" => {"to_apply", "mob_effect"},
    "minecraft:summon_entity" => {"entity", "entity_type"}
  }

  defp effects(%{"type" => type} = effect, tags) when is_map_key(@drawn, type) do
    {key, registry} = @drawn[type]
    Map.update!(effect, key, &members(tags, registry, &1))
  end

  defp effects(%{"sound_id" => _} = sound, _tags), do: Registries.sound(sound)

  defp effects(%{"type" => "minecraft:matching_fluids"} = test, tags),
    do: Map.update!(test, "fluids", &members(tags, "fluid", &1))

  defp effects(%{} = map, tags), do: Map.new(map, fn {k, v} -> {k, effects(v, tags)} end)
  defp effects(list, tags) when is_list(list), do: Enum.map(list, &effects(&1, tags))
  defp effects(other, _tags), do: other

  # The names of a set, in the order its tag has them.
  defp members(tags, registry, "#" <> tag), do: TagFacts.members(tags, registry, tag)
  defp members(_tags, _registry, names), do: List.wrap(names)

  # A tag by its name, or a list of names.
  defp set("#" <> tag), do: tag
  defp set(list), do: List.wrap(list)

  defp voices(%{"adult_sounds" => adult, "baby_sounds" => baby}),
    do: %{"adult" => voices(adult), "baby" => voices(baby)}

  defp voices(sounds) do
    Map.new(sounds, fn {what, sound} ->
      {String.replace_suffix(what, "_sound", ""), Registries.sound(sound)}
    end)
  end

  # -1: none is heard.
  defp sound(nil), do: -1
  defp sound(id), do: Registries.sound(id)

  defp archetype(name, cube, tags) do
    knockback = cube["knockback_modifiers"]
    sounds = cube["sound_settings"]
    contact = cube["contact_damage"]
    explosion = cube["explosion"]

    %{
      "name" => name,
      "items" => set(cube["items"]),
      "modifiers" => cube["attribute_modifiers"],
      "buoyant" => cube["buoyant"] || false,
      "horizontal_power" => knockback["horizontal_power"],
      "vertical_power" => knockback["vertical_power"],
      "hit_sound" => sound(sounds["hit_sound"]),
      "push_sound" => sound(sounds["push_sound"]),
      "push_threshold" => sounds["push_sound_impulse_threshold"],
      "push_cooldown" => sounds["push_sound_cooldown"],
      "explosion" =>
        explosion &&
          %{
            "power" => explosion["power"],
            "fire" => explosion["causes_fire"],
            "fuse" => explosion["fuse"]
          },
      "contact" =>
        contact &&
          %{
            "type" => contact["damage_type"],
            "amount" => contact["amount"],
            "attributed" => contact["attribute_to_source"]
          }
    }
    |> Map.merge(
      case cube["location_based_effects"] do
        [_ | _] = some -> %{"location_based_effects" => effects(some, tags)}
        _ -> %{}
      end
    )
  end

  # The rows under `key` in the order of the registry, each with its element's name
  # under `id`; or by their names.
  defp list(facts, key, id, tags, registry, row) do
    if Registries.changed?(tags, registry) do
      vanilla = Map.new(facts[key], &{&1[id], &1})
      elements = Registries.elements(tags, registry)

      rows =
        for name <- Registries.names(tags, registry) do
          case elements do
            %{^name => element} -> row.(name, element.facts)
            _ -> Map.fetch!(vanilla, name)
          end
        end

      %{facts | key => rows}
    else
      facts
    end
  end

  defp float_bits(value) do
    <<bits::32>> = <<value::float-32>>
    bits
  end

  # A sound's id, or the number of one a pack wrote.
  defp number(nil, _tags), do: nil

  defp number(sound, tags) do
    name = Registries.sound(sound)
    BuiltinRegistries.id("minecraft:sound_event", name) || Registries.own_sounds(tags)[name]
  end

  defp map(facts, key, tags, registry, row) do
    if Registries.changed?(tags, registry) do
      own = Map.new(Registries.elements(tags, registry), fn {n, e} -> {n, row.(e.facts)} end)
      rows = facts[key] |> Map.take(Registries.names(tags, registry)) |> Map.merge(own)
      %{facts | key => rows}
    else
      facts
    end
  end
end
