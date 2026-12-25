defmodule Valimc.Data.TagFacts do
  @moduledoc """
  Generated facts that vanilla made out of its tags, for the tags in force
  (VMC-008b2).

  An oracle writes down what vanilla decides: which states suffocate, what an
  animal eats, how fast a tool is. Where a tag had a say in that, the file holds
  what vanilla's tag made of it. `read!/2` gives the file as the same oracle
  would write it under other tags: as it is for vanilla's, with the parts a tag
  decides worked out again for others. The stage `tag_facts` compares that with
  the oracles themselves on a server whose tags are a pack's.

  Where a definition names its tag comes from `priv/registry/tag_sources.json`
  (`TagSourcesOracle`); the rules vanilla has in code are here.
  """
  import Bitwise
  alias Valimc.Data.{Blocks, ElementFacts, EntityTypes, Facts, Registries, TagClasses, Tags}

  @doc "The files `read!/2` works out again for other tags."
  def files,
    do: ~w(loot/registries.json loot/trades.json physics/block_transformers.json
           physics/dispensers.json physics/growth.json physics/mining_tools.json physics/sleep.json
           registry/block_facts.json registry/hostile_facts.json registry/spawn_facts.json
           registry/village_facts.json) ++ Enum.uniq(ElementFacts.files() ++ TagClasses.files())

  @doc "The facts of `file` under `tags`; also while a module compiles."
  def read!(file, tags) do
    facts = raw(file)

    if tags == Tags.vanilla() do
      facts
    else
      tags = Tags.complete(tags)
      patch(file, ElementFacts.patch(file, facts, tags), tags)
    end
  end

  @doc "The names in vanilla's tag `tag` of `registry`, in the tag's order."
  def names(tags, registry, tag),
    do: tags |> Tags.ids(registry, tag) |> Enum.map(&name(tags, "minecraft:" <> registry, &1))

  @doc "The names in any tag, by its whole name; none in one there is not."
  def members(tags, registry, tag) do
    registry = "minecraft:" <> registry

    case tags do
      %{^registry => %{^tag => ids}} -> Enum.map(ids, &name(tags, registry, &1))
      _ -> []
    end
  end

  @doc "The name of entry `id` of `registry`."
  def name(_tags, "minecraft:block", id), do: "minecraft:" <> Blocks.name(id)
  def name(_tags, "minecraft:entity_type", id), do: EntityTypes.name(id)
  def name(_tags, _registry, name) when is_binary(name), do: name

  def name(tags, registry, id),
    do: Registries.name(tags, registry, id) || elem(entries(registry), id)

  # The names of a registry in the order of their ids, kept for the process that asks.
  defp entries(registry) do
    with nil <- Process.get({__MODULE__, registry}) do
      names = List.to_tuple(raw("registry/tag_files.json")["entries"][registry])
      Process.put({__MODULE__, registry}, names)
      names
    end
  end

  # A module that compiles reads the source tree: the application is not there yet.
  defp raw(file) do
    if Code.can_await_module_compilation?(), do: Facts.load!(file), else: Facts.read!(file)
  end

  defp sources, do: raw("registry/tag_sources.json")
  # A tag as a definition names it: `minecraft:mineable/axe`.
  defp named(tags, registry, "minecraft:" <> tag), do: names(tags, registry, tag)

  @doc false
  def patch(file, facts, tags)

  def patch("registry/block_facts.json", facts, tags) do
    %{"columns" => columns, "flag_bits" => bits, "heightmap_types" => types} = facts
    bit = fn name -> 1 <<< Enum.find_index(bits, &(&1 == name)) end

    {full, suffocating, exception} =
      {bit.("full_collision"), bit.("suffocating"), bit.("connection_exception")}

    own = blocks(for "minecraft:" <> name <- sources()["own_suffocation"], do: name)
    suffocates = states(tags, "causes_suffocation")
    {boxes, vanilla_boxes} = both(tags, "shulker_boxes")
    [fences, doors, portals] = Enum.map(~w(fences doors portals), &states(tags, &1))

    flags =
      column(columns["flags"], fn state, flags ->
        flags =
          if state in own,
            do: flags,
            else: put(flags, suffocating, (flags &&& full) != 0 and state in suffocates)

        flags
        |> put(exception, follows?((flags &&& exception) != 0, state, boxes, vanilla_boxes))
        |> put(bit.("in_fences"), state in fences)
        |> put(bit.("in_doors"), state in doors)
        |> put(bit.("portal"), state in portals)
      end)

    bounce = states(tags, "suppresses_bounce")
    {walls, vanilla_walls} = both(tags, "walls")

    motion =
      column(columns["motion"], fn state, motion ->
        %{
          motion
          | "suppresses_bounce" => state in bounce,
            "support_holds_y" => follows?(motion["support_holds_y"], state, walls, vanilla_walls)
        }
      end)

    dams = states(tags, "blocks_fluid_flow")
    boundary = column(columns["boundary"], &%{&2 | "blocks_flow" => &1 in dams})
    {climbable, glides} = {states(tags, "climbable"), states(tags, "can_glide_through")}
    breaks = states(tags, "fall_damage_resetting")

    climb =
      column(columns["climb"], fn state, climb ->
        %{
          climb
          | "climbable" => state in climbable,
            "glide_through" => state in glides,
            "breaks_fall" => state in breaks
        }
      end)

    tops = states(tags, "blocks_motion_in_heightmap")
    bare = states(tags, "blocks_motion_in_heightmap_no_leaves")
    fluids = expand(columns["fluid"])

    heightmap =
      for {mask, state} <- Enum.with_index(bytes(columns["heightmap"]["states"])), into: <<>> do
        wet = elem(fluids, state)["kind"] != 0

        types
        |> Enum.with_index()
        |> Enum.reduce(mask, fn {type, i}, mask ->
          case type do
            "OCEAN_FLOOR" <> _ -> put(mask, 1 <<< i, state in tops)
            "MOTION_BLOCKING" -> put(mask, 1 <<< i, wet or state in tops)
            "MOTION_BLOCKING_NO_LEAVES" -> put(mask, 1 <<< i, wet or state in bare)
            _ -> mask
          end
        end)
        |> then(&<<&1>>)
      end

    %{
      facts
      | "columns" => %{
          columns
          | "flags" => flags,
            "motion" => motion,
            "boundary" => boundary,
            "climb" => climb,
            "heightmap" => %{columns["heightmap"] | "states" => hex(heightmap)}
        }
    }
  end

  # `WalkNodeEvaluator.getPathTypeFromState`: the first of its tests that holds. What no tag
  # decides the vanilla type tells, as nothing vanilla has in these tags is a door, a rail or leaves.
  def patch("registry/ai_facts.json", facts, tags) do
    types = facts["path_types"] |> Enum.with_index() |> Map.new(fn {t, i} -> {t["name"], i} end)
    kind = types |> Map.new(fn {name, i} -> {i, name} end)
    old_flags = facts["path_flags"] |> bytes() |> List.to_tuple()
    fluids = expand(raw("registry/block_facts.json")["columns"]["fluid"])
    burning = burning(tags)

    [trapdoors, speleothems, fences, walls, jumped] =
      Enum.map(~w(trapdoors speleothems fences walls frog_prefer_jump_to), &states(tags, &1))

    pads = blocks(~w(lily_pad big_dripleaf))
    rose = blocks(["wither_rose"])
    air = blocks(~w(air cave_air void_air))
    gates = by_state("_fence_gate", &(&1["open"] == "false"))

    path_types =
      for {old, state} <- Enum.with_index(bytes(facts["path_type_states"])), into: <<>> do
        old = kind[old]

        new =
          cond do
            state in air -> "open"
            state in trapdoors or state in pads -> "trapdoor"
            old in ~w(powder_snow damaging sticky_honey cocoa) -> old
            state in rose or state in speleothems -> "damage_cautious"
            elem(fluids, state)["kind"] == 2 -> "lava"
            state in burning -> "fire"
            old in ~w(door_open door_wood_closed door_iron_closed rail leaves) -> old
            state in fences or state in walls or state in gates -> "fence"
            (elem(old_flags, state) &&& 1) == 0 -> "blocked"
            elem(fluids, state)["kind"] == 1 -> "water"
            true -> "open"
          end

        <<Map.fetch!(types, new)>>
      end

    path_flags =
      for state <- 0..(tuple_size(old_flags) - 1),
          into: <<>>,
          do: <<put(elem(old_flags, state), 16, state in jumped)>>

    crystal = MapSet.new(Tags.ids(tags, "block", "crystal_sound_blocks"))
    sounds = List.to_tuple(facts["step_sounds"]["types"])

    {rows, blocks} =
      facts["step_sounds"]["blocks"]
      |> Enum.with_index(fn row, block ->
        List.replace_at(elem(sounds, row), 6, block in crystal)
      end)
      |> index()

    %{
      facts
      | "path_type_states" => hex(path_types),
        "path_flags" => hex(path_flags),
        "step_sounds" => %{"types" => rows, "blocks" => blocks}
    }
  end

  def patch("registry/spawn_facts.json", facts, tags) do
    %{"bit_names" => names, "bits" => bits, "palette" => palette} = states = facts["states"]
    palette = List.to_tuple(palette)
    burning = burning(tags)

    # The tags stand between the tests of code and the blocks asked for by name.
    tagged =
      for {name, i} <- Enum.with_index(names),
          i >= 4 and i < Enum.find_index(names, &(&1 == "grass_block")),
          do: {1 <<< i, states(tags, name)}

    {palette, bits} =
      for {word, state} <- Enum.with_index(bytes(bits)) do
        Enum.reduce([{1 <<< 1, burning} | tagged], elem(palette, word), fn {bit, states}, word ->
          put(word, bit, state in states)
        end)
      end
      |> index()

    breathing = names(tags, "entity_type", "can_breathe_under_water")

    types =
      Map.new(facts["types"], fn
        {name, %{"water_breather" => _} = type} ->
          {name, %{type | "water_breather" => name in breathing}}

        type ->
          type
      end)

    %{
      facts
      | "types" => types,
        "states" => %{states | "palette" => palette, "bits" => hex(:binary.list_to_bin(bits))}
    }
  end

  # `DismountHelper` and `EntityType.isBlockDangerous` for a player.
  def patch("physics/sleep.json", facts, tags) do
    %{"columns" => columns, "flag_bits" => bits} =
      patch("registry/block_facts.json", raw("registry/block_facts.json"), tags)

    suffocating = 1 <<< Enum.find_index(bits, &(&1 == "suffocating"))
    flags = expand(columns["flags"])
    burning = burning(tags)
    hurting = blocks(~w(wither_rose sweet_berry_bush cactus powder_snow))
    [immune, inside] = Enum.map(~w(default_immune_to invalid_spawn_inside), &states(tags, &1))

    flags =
      for state <- 0..(tuple_size(flags) - 1), into: <<>> do
        dangerous = state not in immune and (state in burning or state in hurting)

        <<0
          |> put(1, (elem(flags, state) &&& suffocating) != 0)
          |> put(2, dangerous)
          |> put(4, state in inside)>>
      end

    {climbable, vanilla} = both(tags, "climbable")
    shapes = expand(columns["shape"])
    floors = List.to_tuple(facts["floors"])

    {floors, floor_states} =
      for {floor, state} <- Enum.with_index(bytes(facts["floor_states"])) do
        cond do
          state in climbable -> nil
          state in vanilla -> top(elem(shapes, state))
          true -> elem(floors, floor)
        end
      end
      |> index([nil])

    %{
      facts
      | "flags" => hex(flags),
        "floors" => floors,
        "floor_states" => hex(:binary.list_to_bin(floor_states))
    }
  end

  # `LivingEntity.canBeAffected`, of whose three tags the first that holds decides, and
  # what a few types refuse by their class.
  @refused %{
    "minecraft:wither" => ["minecraft:wither"],
    "minecraft:wither_skeleton" => ["minecraft:wither"],
    "minecraft:nautilus" => ["minecraft:poison"],
    "minecraft:zombie_nautilus" => ["minecraft:poison"],
    "minecraft:spider" => ["minecraft:poison"],
    "minecraft:cave_spider" => ["minecraft:poison"],
    "minecraft:parched" => ["minecraft:weakness"]
  }
  @effects ~w(minecraft:regeneration minecraft:weakness minecraft:poison minecraft:wither
              minecraft:oozing minecraft:infested)

  def patch("registry/hostile_facts.json", facts, tags) do
    [infested, oozing, unpoisoned] =
      Enum.map(
        ~w(immune_to_infested immune_to_oozing ignores_poison_and_regen),
        &names(tags, "entity_type", &1)
      )

    immunities =
      for name <- EntityTypes.names(),
          EntityTypes.living?(name) and name != "minecraft:player",
          by_tag =
            (cond do
               name in infested -> ["minecraft:infested"]
               name in oozing -> ["minecraft:oozing"]
               name in unpoisoned -> ["minecraft:regeneration", "minecraft:poison"]
               true -> []
             end),
          refused = Enum.filter(@effects, &(&1 in by_tag or &1 in Map.get(@refused, name, []))),
          refused != [],
          into: %{},
          do: {name, refused}

    worn = sources()["equippable"]

    equippable =
      Map.new(facts["equippable"], fn {item, row} ->
        case worn[item] do
          nil -> {item, row}
          tag -> {item, List.replace_at(row, 1, named(tags, "entity_type", tag))}
        end
      end)

    %{facts | "effect_immunities" => immunities, "equippable" => equippable}
  end

  def patch("registry/village_facts.json", facts, tags) do
    poi_tags = Map.fetch!(tags, "minecraft:point_of_interest_type")

    held =
      for {tag, ids} <- Enum.sort(poi_tags), id <- ids, reduce: %{} do
        held ->
          Map.update(
            held,
            name(tags, "minecraft:point_of_interest_type", id),
            [tag],
            &(&1 ++ [tag])
          )
      end

    acquirable = Enum.sort(names(tags, "point_of_interest_type", "acquirable_job_site"))

    # Only who has no job yet asks the tag; the others look for their own.
    professions =
      Enum.map(facts["professions"], fn
        %{"name" => "minecraft:none"} = none -> %{none | "acquirable" => acquirable}
        profession -> profession
      end)

    placed =
      for [id, _root, _post, state | _] <- raw("physics/placement.json")["items"],
          into: %{},
          do: {id, Blocks.default_state(Blocks.name(Blocks.block_id(state)))}

    seeds =
      for id <- Tags.ids(tags, "item", "villager_plantable_seeds"),
          state = placed[id],
          into: %{},
          do: {name(tags, "minecraft:item", id), state}

    %{
      facts
      | "poi_types" =>
          Map.new(facts["poi_types"], fn {name, type} ->
            {name, %{type | "tags" => Map.get(held, name, [])}}
          end),
        "professions" => professions,
        "villager_picks_up" => names(tags, "item", "villager_picks_up"),
        "villager_plantable_seeds" => seeds
    }
  end

  # What each animal's `isFood` asks, where the tag is not of its own name.
  @foods %{
    "mooshroom" => "cow_food",
    "donkey" => "horse_food",
    "mule" => "horse_food",
    "skeleton_horse" => "horse_food",
    "trader_llama" => "llama_food",
    "zombie_nautilus" => "nautilus_food"
  }
  @no_food ~w(parrot polar_bear)

  def patch("registry/animal_facts.json", facts, tags) do
    animals =
      Map.new(facts["animals"], fn
        {"minecraft:" <> name = type, row} when name not in @no_food ->
          food = names(tags, "item", @foods[name] || name <> "_food")
          {type, %{row | "food" => Enum.sort(food)}}

        animal ->
          animal
      end)

    %{facts | "animals" => animals}
  end

  def patch("protocol/instruments.json", facts, tags) do
    %{
      facts
      | "regular" => names(tags, "instrument", "regular_goat_horns"),
        "screaming" => names(tags, "instrument", "screaming_goat_horns")
    }
  end

  def patch("loot/registries.json", facts, tags) do
    sources = sources()["enchantments"]
    registry = %{"exclusive_set" => "enchantment"}
    own = Registries.elements(tags, "minecraft:enchantment")

    enchantments =
      Enum.map(facts["enchantments"], fn
        %{"id" => id} = enchantment when is_map_key(own, id) ->
          enchantment

        enchantment ->
          Enum.reduce(sources[enchantment["id"]] || %{}, enchantment, fn {set, tag},
                                                                         enchantment ->
            %{enchantment | set => named(tags, Map.get(registry, set, "item"), tag)}
          end)
      end)

    %{facts | "enchantments" => enchantments}
  end

  def patch("loot/trades.json", facts, tags) do
    sources = sources()["trade_sets"]

    sets =
      Map.new(facts["sets"], fn {id, set} ->
        case sources[id] do
          nil -> {id, set}
          tag -> {id, %{set | "trades" => named(tags, "villager_trade", tag)}}
        end
      end)

    potions =
      for {tag, ids} <- Map.fetch!(tags, "minecraft:potion"),
          into: %{},
          do: {tag, Enum.map(ids, &name(tags, "minecraft:potion", &1))}

    %{facts | "sets" => sets, "tags" => %{"minecraft:potion" => potions}}
  end

  def patch("physics/mining_tools.json", facts, tags) do
    tools = sources()["tools"]
    profiles = List.to_tuple(facts["profiles"])
    items = entries("minecraft:item")
    <<bytes::binary>> = Base.decode16!(facts["items"], case: :lower)

    {profiles, indexes} =
      for {profile, id} <- Enum.with_index(for <<i::16 <- bytes>>, do: elem(profiles, i)) do
        case tools[elem(items, id)] do
          nil ->
            profile

          sources ->
            rules =
              Enum.zip_with(profile["rules"], sources, fn
                rule, nil ->
                  rule

                rule, "minecraft:" <> tag ->
                  %{rule | "blocks" => Enum.sort(Tags.ids(tags, "block", tag))}
              end)

            %{profile | "rules" => rules}
        end
      end
      |> index()

    %{facts | "profiles" => profiles, "items" => hex(for i <- indexes, into: <<>>, do: <<i::16>>)}
  end

  @swallowed %{
    "kind" => "registered",
    "class" => "net.minecraft.core.dispenser.SulfurCubeBlockDispenseItemBehavior"
  }

  # `DispenserBlock.getDefaultDispenseMethod`: the tag has its say after what an item
  # registers and what is worn.
  def patch("physics/dispensers.json", facts, tags) do
    others = Map.reject(facts["items"], fn {_, entry} -> entry == @swallowed end)

    swallowed =
      for "minecraft:" <> name <- names(tags, "item", "sulfur_cube_swallowable"),
          default?(others[name]),
          into: %{},
          do: {name, @swallowed}

    %{facts | "items" => Map.merge(others, swallowed)}
  end

  def patch("physics/growth.json", facts, tags) do
    placed = sources()["placed_features"]
    grown = MapSet.new(names(tags, "worldgen/feature", "can_spawn_from_bone_meal"))

    features =
      for {biome, %{"features" => steps}} <- raw("worldgen/biomes.json"),
          features =
            for(
              step <- steps,
              feature <- step,
              one <- Map.get(placed, feature, []),
              one in grown,
              do: one
            ),
          features != [],
          into: %{},
          do: {biome, features}

    %{facts | "bone_meal_features" => features}
  end

  # The first entry of shovels and hoes; a hoe's makes dirt of coarse dirt after it.
  def patch("physics/block_transformers.json", facts, tags) do
    first = fn transformers, tool, results ->
      Map.update!(transformers, tool, fn [first | rest] ->
        [%{first | "results" => results} | rest]
      end)
    end

    turned = fn tag, block ->
      for state <- Enum.sort(Tags.block_states(tags, tag)),
          do: [state, Blocks.default_state(block), -1]
    end

    tilled = turned.("turns_into_farmland", "farmland")
    coarse = Blocks.default_state("coarse_dirt")

    tilled =
      if Enum.any?(tilled, &(hd(&1) == coarse)),
        do: tilled,
        else: Enum.sort([[coarse, Blocks.default_state("dirt"), -1] | tilled])

    transformers =
      facts["transformers"]
      |> first.("hoe", tilled)
      |> first.("shovel", turned.("turns_into_dirt_path", "dirt_path"))

    %{facts | "transformers" => transformers}
  end

  @classes TagClasses.files()
  def patch(file, facts, tags) when file in @classes do
    # In the order of the registry: none, flowing water, water, flowing lava, lava.
    fluids =
      raw("registry/block_facts.json")["columns"]["fluid"]
      |> expand()
      |> Tuple.to_list()
      |> Enum.map(fn
        %{"kind" => 0} -> 0
        %{"kind" => kind, "source" => source} -> 2 * kind - if(source, do: 0, else: 1)
      end)

    TagClasses.patch(file, facts, tags, raw("physics/tag_classes.json"), List.to_tuple(fluids))
  end

  # What only elements decide.
  def patch(file, facts, _tags)
      when file in ~w(physics/jukebox_songs.json registry/combat_facts.json
                      registry/enchantments.json registry/environment.json
                      registry/hanging_facts.json),
      do: facts

  # What an item without a behaviour of its own does; a spawn egg's comes after the tag's.
  defp default?(nil), do: true
  defp default?(entry), do: String.ends_with?(entry["class"] || "", ".SpawnEggItemBehavior")

  # ## States

  defp states(tags, tag), do: MapSet.new(Tags.block_states(tags, tag))
  defp both(tags, tag), do: {states(tags, tag), states(Tags.vanilla(), tag)}

  defp blocks(names),
    do: for(name <- names, state <- Blocks.states(name), into: MapSet.new(), do: state)

  # The states of the blocks whose name ends in `suffix` with properties that `keep` takes.
  defp by_state(suffix, keep) do
    for block <- 0..(Blocks.block_count() - 1),
        name = Blocks.name(block),
        String.ends_with?(name, suffix),
        state <- Blocks.states(name),
        keep.(Map.new(Blocks.properties(state))),
        into: MapSet.new(),
        do: state
  end

  # `NodeEvaluator.isBurningBlock`; a campfire only while lit.
  defp burning(tags) do
    lit =
      for state <- Tags.block_states(tags, "campfires"),
          {"lit", "true"} in Blocks.properties(state),
          into: MapSet.new(),
          do: state

    tags
    |> states("fire")
    |> MapSet.union(lit)
    |> MapSet.union(blocks(~w(lava magma_block lava_cauldron)))
  end

  # A test that a tag or something else makes true, the something else unlike the tag.
  defp follows?(old, state, now, vanilla),
    do: state in now or (old and state not in vanilla)

  defp put(mask, bit, true), do: mask ||| bit
  defp put(mask, bit, false), do: mask &&& bnot(bit)

  # A collision shape's top, nil when it is empty.
  defp top(%{"boxes" => []}), do: nil
  defp top(%{"boxes" => boxes}), do: boxes |> Enum.map(&Enum.at(&1, 4)) |> Enum.max()
  defp top(%{"context" => "minecraft:scaffolding"}), do: 1.0
  defp top(%{"context" => "minecraft:powder_snow"}), do: nil
  defp top(%{"shape" => shape}), do: top(shape)
  defp top(_context), do: nil

  # ## Columns: a palette and an index of one or two bytes for each state

  defp bytes(hex), do: hex |> Base.decode16!(case: :lower) |> :binary.bin_to_list()
  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  defp expand(%{"palette" => palette, "states" => states}) do
    palette = List.to_tuple(palette)
    states |> indexes() |> Enum.map(&elem(palette, &1)) |> List.to_tuple()
  end

  defp indexes(hex) do
    bytes = Base.decode16!(hex, case: :lower)

    if byte_size(bytes) == Blocks.state_count(),
      do: :binary.bin_to_list(bytes),
      else: for(<<i::16 <- bytes>>, do: i)
  end

  defp column(%{"states" => states} = column, change) do
    {palette, indexes} =
      column |> expand() |> Tuple.to_list() |> Enum.with_index(&change.(&2, &1)) |> index()

    wide? = byte_size(states) == 4 * Blocks.state_count()
    if not wide? and length(palette) > 256, do: raise("a column of facts outgrew its byte")

    states =
      if wide?,
        do: for(i <- indexes, into: <<>>, do: <<i::16>>),
        else: :binary.list_to_bin(indexes)

    %{column | "palette" => palette, "states" => hex(states)}
  end

  # The values that occur, each once in the order they do, and which each one is.
  defp index(values, first \\ []) do
    seen = first |> Enum.with_index() |> Map.new()

    {indexes, seen} =
      Enum.map_reduce(values, seen, fn value, seen ->
        case seen do
          %{^value => i} -> {i, seen}
          _ -> {map_size(seen), Map.put(seen, value, map_size(seen))}
        end
      end)

    {seen |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0)), indexes}
  end
end
