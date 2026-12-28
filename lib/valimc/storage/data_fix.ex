defmodule Valimc.Storage.DataFix do
  @moduledoc """
  Region and entity chunks and player files of older data versions, upgraded as vanilla's
  data fixers upgrade them (VMC-028d).

  ValiMC upgrades them from data version #{4671} (1.21.11) on. Vanilla's fixer
  (`DataFixers`) has these fixes after it, each applied, in order, to data older
  than its schema:

  | Schema | Vanilla fix | Change |
  |---|---|---|
  | 4763 | `VillagerSetVillagerDataFinalized`, `ZombieVillagerSetVillagerDataFinalized` | villagers get `VillagerDataFinalized` |
  | 4769 | `StonecutterRecipeRenameFix` | eleven recipes in a player's recipe book get other names |
  | 4885 | `RemoveBlockEntityTagFix` | beds are no block entities any more, in chunks, items and falling blocks |
  | 4888 | `RenameNameplateToNameTagFix` | the attribute `nameplate_distance` is `name_tag_distance` |
  | 4996 | `PotDecorationsComponentUnflatteningFix` | `minecraft:pot_decorations`: a list of four item ids becomes `back`, `left`, `right` and `front` compounds of `id` (bricks where missing) |
  | 4996.1 | `PotDecorationsBlockEntityUnflatteningFix` | a decorated pot's `sherds` likewise (four bricks when it has none) |
  | 4997 | `BlendingDataFix` | `blending_data` is dropped, for the same fix at 5122 to make |
  | 5002 | `SignsOpFlagFix` | signs and hanging signs get `allow_op_features` |
  | 5006 | `BlockStateFieldNamesFix` | block states' `Name` and `Properties` become `id` and `properties` |
  | 5007 | `SwingAnimationComponentSplitFix` | `minecraft:swing_animation` becomes `attack_animation` and `interact_animation` |
  | 5008 | `ExplorerMapItemFix`, `MapColorComponentRemovalFix` | a filled map with an explorer decoration becomes its explorer map item (without its legacy name); `minecraft:map_color` is dropped |
  | 5009 | `BlendingDataNoValueHeightFix` | blending heights become floats |
  | 5012 | `ItemRenameFix` | the explorer map items get their final ids |
  | 5013 | `MergeTerrainChunkStatusFix` | the noise and surface statuses become biomes (their block states dropped), carvers becomes terrain |
  | 5014 | `RemoveBlockTransformerComponentFix` | `minecraft:block_transformer` is dropped |
  | 5016 | `UnfilledBuriedTreasureMapFix` | an empty map named as a buried treasure map takes the item's own name |
  | 5116 | `MoveNoiseBiomesFix` | `Status` and `below_zero_retrogen` are `status` and `retrogen`; a section's `biomes`, one for every four blocks, are its `noise_biomes`, and a chunk past them goes back to `noise_biomes` with a `retrogen` that has its biomes made again |
  | 5122 | `BlendingDataFix` | an overworld chunk with a status beyond biomes, its own or its retrogen's, is marked for blending with new terrain (`blending_data` of sections −4 to 20, or 0 to 16 where it was generated below zero again) |
  | 5123 | `FluidRenameFix` | a pending tick of `flowing_water` or `flowing_lava` is one of `water` or `lava` |
  | 5125 | `DefaultComponentSoundRemainderFix` | `minecraft:equippable` and `minecraft:consumable` name the sounds that were theirs without a word |
  | 5138 | `ClearLevelChunkHeightmapsFix` | the heightmaps of a finished chunk are dropped, to be counted again |

  A structure file (VMC-060b1) is upgraded from data version #{4325} (1.21.5) on,
  by two more fixes that reach what one holds:

  | Schema | Vanilla fix | Change |
  |---|---|---|
  | 4541 | `LegacyBlockRenameFix`, `ItemRenameFix` | `minecraft:chain` is `minecraft:iron_chain`, as a block and as an item |
  | 4649 | `TridentAnimationFix` | a `minecraft:consumable` with the animation `spear` has `trident` |

  Of the schemas between, one changes nothing (4420, an area effect cloud's
  particle) and two only fields that snapshots had. Before 1.21.5 the text of
  signs and names is JSON, and before 1.20.5 items have no components.

  The other schemas in that range add types (entities, blocks, items) or fix
  client options and change no stored data. ValiMC applies each fix where its
  type occurs in a chunk: block states at the keys vanilla's schemas type as
  block states, block entities in `block_entities`, a falling block's
  `TileEntityData` and the `minecraft:block_entity_data` component, data
  components under `components`, item stacks by their `id`; never inside
  `minecraft:custom_data`, `minecraft:bucket_entity_data` or a marker's
  `data`, which vanilla does not type. Stage `world_upgrade`
  compares every result with vanilla's own fixer.

  Files ValiMC only reads a few fields of (`level.dat`'s spawn, the generation
  settings) and what a world saves outside its chunks are read as they are
  (`readable/2`): those fixes do not touch them, and the copies an import keeps
  for export stay at their version, which vanilla upgrades when it opens the
  export. A world older than 26.2 has its folders elsewhere, so vanilla must open
  it first (its `level.dat` is refused here). With `--forceUpgrade` that upgrades
  the chunks, but only moves the files of players and of saved data and leaves
  them at the version that wrote them: hence 1.21.11.
  """
  alias Valimc.Storage.Schema

  @oldest 4671
  @oldest_structure 4325
  # The folders are where they are now.
  @oldest_level 4899

  # {DataFixUtils.makeKey(version, subversion), fix}, in DataFixers' order.
  @fixes [
    {45_410, :iron_chain},
    {46_490, :trident_animation},
    {47_630, :villager_data_finalized},
    {47_690, :stonecutter_recipes},
    {48_850, :remove_bed_block_entity},
    {48_880, :name_tag_attribute},
    {49_960, :pot_decorations_component},
    {49_961, :pot_decorations_block_entity},
    {49_970, :no_blending_data},
    {50_020, :sign_op_flag},
    {50_060, :block_state_field_names},
    {50_070, :swing_animation_split},
    {50_080, :explorer_map_items},
    {50_080, :map_color_removal},
    {50_090, :blending_heights},
    {50_120, :explorer_map_rename},
    {50_130, :merge_terrain_status},
    {50_140, :remove_block_transformer},
    {50_160, :unfilled_buried_treasure_map},
    {51_160, :noise_biomes},
    {51_220, :blending_data},
    {51_230, :fluid_names},
    {51_250, :default_sounds},
    {51_380, :heightmaps}
  ]

  # Fields vanilla's schemas type as block states (`References.BLOCK_STATE`).
  @state_keys ~w(blockState DisplayState inBlockState BlockState carriedBlockState block_state)

  @decoration_items %{
    "minecraft:mansion" => {"minecraft:woodland_explorer_map", "filled_map.mansion"},
    "minecraft:monument" => {"minecraft:ocean_explorer_map", "filled_map.monument"},
    "minecraft:trial_chambers" => {"minecraft:trial_explorer_map", "filled_map.trial_chambers"},
    "minecraft:jungle_temple" => {"minecraft:jungle_explorer_map", "filled_map.explorer_jungle"},
    "minecraft:swamp_hut" => {"minecraft:swamp_explorer_map", "filled_map.explorer_swamp"},
    "minecraft:village_desert" => {"minecraft:desert_village_map", "filled_map.village_desert"},
    "minecraft:village_plains" => {"minecraft:plains_village_map", "filled_map.village_plains"},
    "minecraft:village_savanna" =>
      {"minecraft:savanna_village_map", "filled_map.village_savanna"},
    "minecraft:village_snowy" => {"minecraft:snowy_village_map", "filled_map.village_snowy"},
    "minecraft:village_taiga" => {"minecraft:taiga_village_map", "filled_map.village_taiga"},
    "minecraft:red_x" => {"minecraft:buried_treasure_map", "filled_map.buried_treasure"}
  }

  @renamed_items %{
    "minecraft:ocean_explorer_map" => "minecraft:ocean_monument_map",
    "minecraft:swamp_explorer_map" => "minecraft:swamp_hut_map",
    "minecraft:trial_explorer_map" => "minecraft:buried_trial_chambers_map",
    "minecraft:woodland_explorer_map" => "minecraft:woodland_mansion_map",
    "minecraft:jungle_explorer_map" => "minecraft:jungle_pyramid_map"
  }

  @renamed_recipes %{
    "minecraft:chiseled_stone_bricks_stone_from_stonecutting" =>
      "minecraft:chiseled_stone_bricks_from_stone_stonecutting",
    "minecraft:end_stone_brick_slab_from_end_stone_brick_stonecutting" =>
      "minecraft:end_stone_brick_slab_from_end_stone_bricks_stonecutting",
    "minecraft:end_stone_brick_stairs_from_end_stone_brick_stonecutting" =>
      "minecraft:end_stone_brick_stairs_from_end_stone_bricks_stonecutting",
    "minecraft:end_stone_brick_wall_from_end_stone_brick_stonecutting" =>
      "minecraft:end_stone_brick_wall_from_end_stone_bricks_stonecutting",
    "minecraft:mossy_stone_brick_slab_from_mossy_stone_brick_stonecutting" =>
      "minecraft:mossy_stone_brick_slab_from_mossy_stone_bricks_stonecutting",
    "minecraft:mossy_stone_brick_stairs_from_mossy_stone_brick_stonecutting" =>
      "minecraft:mossy_stone_brick_stairs_from_mossy_stone_bricks_stonecutting",
    "minecraft:mossy_stone_brick_wall_from_mossy_stone_brick_stonecutting" =>
      "minecraft:mossy_stone_brick_wall_from_mossy_stone_bricks_stonecutting",
    "minecraft:prismarine_brick_slab_from_prismarine_stonecutting" =>
      "minecraft:prismarine_brick_slab_from_prismarine_bricks_stonecutting",
    "minecraft:prismarine_brick_stairs_from_prismarine_stonecutting" =>
      "minecraft:prismarine_brick_stairs_from_prismarine_bricks_stonecutting",
    "minecraft:quartz_slab_from_stonecutting" =>
      "minecraft:quartz_slab_from_quartz_block_stonecutting",
    "minecraft:stone_brick_walls_from_stone_stonecutting" =>
      "minecraft:stone_brick_wall_from_stone_stonecutting"
  }

  # Components vanilla's schemas leave untyped: no fix reaches inside them.
  @untyped ~w(minecraft:custom_data minecraft:bucket_entity_data)

  @statuses ~w(empty structure_starts structure_references noise_biomes biomes terrain features
    initialize_light light spawn full) |> Enum.map(&("minecraft:" <> &1))
  @before_biomes Enum.take(@statuses, 4)
  @skip_blending Enum.take(@statuses, 5)
  @fluids %{
    "minecraft:flowing_water" => "minecraft:water",
    "minecraft:flowing_lava" => "minecraft:lava"
  }
  @counted ~w(WORLD_SURFACE OCEAN_FLOOR MOTION_BLOCKING MOTION_BLOCKING_NO_LEAVES)
  @intermediate ~w(minecraft:noise minecraft:surface)
  @sherd_sides ~w(back left right front)

  @doc "The oldest data version ValiMC upgrades a file of `kind` from."
  def oldest(:structure), do: @oldest_structure
  def oldest(_kind), do: @oldest

  @doc """
  A region (`:chunk`) or entities (`:entities`) chunk, a `:player` file or a
  `:structure`, at
  the pinned data version: `{:ok, root}` (upgraded when older, `DataVersion` set), or
  `Schema.check/2`'s error for a version ValiMC does not upgrade. `dimension`
  is the chunk's, as vanilla's chunk storage passes it to the fixer.
  """
  def upgrade(kind, root, dimension \\ "minecraft:overworld")
      when kind in [:chunk, :entities, :player, :structure] do
    current = Schema.data_version()
    oldest = oldest(kind)

    case Schema.version(kind, root) do
      version when is_integer(version) and version >= oldest and version < current ->
        {:compound, fields} =
          Enum.reduce(@fixes, root, fn {key, fix}, tag ->
            if key > version * 10, do: fix(fix, kind, tag, dimension), else: tag
          end)

        {:ok, {:compound, Map.put(fields, "DataVersion", {:int, current})}}

      _ ->
        with {:ok, _} <- Schema.check(kind, root), do: {:ok, root}
    end
  end

  @doc """
  Accept a file of `kind` whose fields ValiMC reads have not changed since
  `oldest/1`, or for `level.dat` since the folders are where they are now:
  `{:ok, version}`, or `Schema.check/2`'s error.
  """
  def readable(kind, root) do
    oldest = if kind == :level, do: @oldest_level, else: @oldest

    case Schema.version(kind, root) do
      version when is_integer(version) and version >= oldest ->
        if version < Schema.data_version(), do: {:ok, version}, else: Schema.check(kind, root)

      _ ->
        Schema.check(kind, root)
    end
  end

  ## Fixes on the chunk root

  defp fix(:no_blending_data, :chunk, {:compound, root}, _),
    do: {:compound, Map.delete(root, "blending_data")}

  defp fix(:noise_biomes, :chunk, {:compound, root}, _) do
    root = root |> rename("Status", "status") |> rename("below_zero_retrogen", "retrogen")
    old = status_name(root["status"])

    root =
      if old == "minecraft:biomes",
        do: %{root | "status" => {:string, "minecraft:noise_biomes"}},
        else: root

    status = status_name(root["status"])
    again? = status not in @before_biomes

    root =
      with %{"sections" => {:list, {:compound, sections}}} <- root do
        sections = for section <- sections, do: rename(section, "biomes", "noise_biomes")
        %{root | "sections" => {:list, {:compound, sections}}}
      end

    retrogen =
      case root["retrogen"] do
        {:compound, retrogen} ->
          again = again(status, status_name(retrogen["target_status"]), again?)

          Map.merge(retrogen, %{
            "statuses_to_rerun" => strings(again),
            "has_below_zero_retrogen" => {:byte, 1}
          })

        _ when again? ->
          %{
            "statuses_to_rerun" => strings(["minecraft:biomes"]),
            "target_status" => {:string, status}
          }

        _ ->
          nil
      end

    root = if retrogen, do: Map.put(root, "retrogen", {:compound, retrogen}), else: root

    {:compound,
     if(again?, do: Map.put(root, "status", {:string, "minecraft:noise_biomes"}), else: root)}
  end

  defp fix(:blending_data, :chunk, {:compound, root}, dimension) do
    root = Map.delete(root, "blending_data")

    blending =
      cond do
        dimension != "minecraft:overworld" or not Map.has_key?(root, "status") ->
          nil

        status_name(root["status"]) not in @skip_blending ->
          {-64, 384}

        match?({:compound, _}, root["retrogen"]) ->
          {:compound, retrogen} = root["retrogen"]

          cond do
            status_name(retrogen["target_status"]) in @skip_blending -> nil
            retrogen["has_below_zero_retrogen"] in [nil, {:byte, 0}] -> {-64, 384}
            true -> {0, 256}
          end

        true ->
          nil
      end

    {:compound,
     case blending do
       nil ->
         root

       {bottom, height} ->
         Map.put(
           root,
           "blending_data",
           {:compound,
            %{
              "min_section" => {:int, Bitwise.bsr(bottom, 4)},
              "max_section" => {:int, Bitwise.bsr(bottom + height, 4)}
            }}
         )
     end}
  end

  defp fix(:fluid_names, :chunk, {:compound, root}, _) do
    root = fluid_ticks(root, "fluid_ticks")

    {:compound,
     case root["UpgradeData"] do
       {:compound, data} ->
         %{root | "UpgradeData" => {:compound, fluid_ticks(data, "neighbor_fluid_ticks")}}

       _ ->
         root
     end}
  end

  defp fix(:heightmaps, :chunk, {:compound, root}, _) do
    case root["Heightmaps"] do
      {:compound, maps} ->
        {:compound, %{root | "Heightmaps" => {:compound, Map.drop(maps, @counted)}}}

      _ ->
        {:compound, root}
    end
  end

  defp fix(:blending_heights, :chunk, {:compound, root}, _) do
    case root["blending_data"] do
      {:compound, %{"heights" => heights} = blending} ->
        floats = for value <- elements(heights), do: height(value)
        heights = if floats == [], do: {:list, {:end, []}}, else: {:list, {:float, floats}}
        {:compound, %{root | "blending_data" => {:compound, %{blending | "heights" => heights}}}}

      _ ->
        {:compound, root}
    end
  end

  defp fix(:merge_terrain_status, :chunk, {:compound, root}, _) do
    old = status_name(root["Status"], "minecraft:empty")
    root = Map.put(root, "Status", {:string, terrain_status(old)})

    {root, old_target} =
      case root["below_zero_retrogen"] do
        {:compound, retrogen} ->
          target = status_name(retrogen["target_status"], "minecraft:empty")
          retrogen = Map.put(retrogen, "target_status", {:string, terrain_status(target)})
          {Map.put(root, "below_zero_retrogen", {:compound, retrogen}), target}

        _ ->
          {root, nil}
      end

    target_intermediate = old_target != nil and old_target in @intermediate

    if old in @intermediate or target_intermediate do
      keep_above = old_target != nil and not target_intermediate
      root = Map.drop(root, ["Heightmaps", "blending_data"])

      sections =
        case root["sections"] do
          {:list, {:compound, sections}} ->
            {:list,
             {:compound,
              Enum.map(sections, fn section ->
                y =
                  case section["Y"] do
                    {:byte, y} -> y
                    _ -> 0
                  end

                if y >= 0 and keep_above,
                  do: section,
                  else: Map.delete(section, "block_states")
              end)}}

          other ->
            other
        end

      {:compound, if(sections, do: Map.put(root, "sections", sections), else: root)}
    else
      {:compound, root}
    end
  end

  defp fix(fix, _kind, tag, _)
       when fix in [
              :blending_data,
              :blending_heights,
              :fluid_names,
              :heightmaps,
              :merge_terrain_status,
              :no_blending_data,
              :noise_biomes
            ],
       do: tag

  # A structure's blocks hold block entities under `nbt`, and one saved with
  # several palettes has a list of them.
  defp fix(fix, :structure, tag, _) do
    {:compound, root} = walk(tag, fix)

    root =
      with %{"blocks" => {:list, {:compound, blocks}}} <- root do
        blocks =
          for block <- blocks do
            case block do
              %{"nbt" => {:compound, nbt} = tag} ->
                if fix == :remove_bed_block_entity and bed?(tag),
                  do: Map.delete(block, "nbt"),
                  else: %{block | "nbt" => {:compound, block_entity(fix, nbt)}}

              _ ->
                block
            end
          end

        %{root | "blocks" => {:list, {:compound, blocks}}}
      end

    root =
      with %{"palettes" => {:list, {:list, palettes}}} <- root do
        palettes =
          for palette <- palettes do
            with {:compound, states} <- palette,
                 do: {:compound, Enum.map(states, &element(fix, "palette", &1))}
          end

        %{root | "palettes" => {:list, {:list, palettes}}}
      end

    {:compound, root}
  end

  ## Fixes wherever their type occurs

  defp fix(fix, _kind, tag, _), do: walk(tag, fix)

  # Visit every compound below `tag` (not inside custom data), applying `fix`
  # to the compounds it concerns; `key` is the parent's key.
  defp walk(tag, fix, key \\ nil)

  defp walk({:compound, fields}, fix, key) do
    marker = fields["id"] == {:string, "minecraft:marker"}

    fields =
      Map.new(fields, fn
        {name, value} when name in @untyped -> {name, value}
        # A marker's data is free-form, as custom data is.
        {"data" = name, value} when marker -> {name, value}
        {name, value} -> {name, walk(value, fix, name)}
      end)

    {:compound, at(fix, key, fields)}
  end

  defp walk({:list, {:compound, entries}}, fix, key) do
    entries =
      if fix == :remove_bed_block_entity and key == "block_entities",
        do: Enum.reject(entries, &bed?({:compound, &1})),
        else: entries

    {:list,
     {:compound,
      Enum.map(entries, fn entry ->
        {:compound, entry} = walk({:compound, entry}, fix, nil)
        if key in ["block_entities", "palette"], do: element(fix, key, entry), else: entry
      end)}}
  end

  defp walk({:list, {:list, lists}}, fix, _key) do
    {:list, {:list, Enum.map(lists, fn list -> elem(walk({:list, list}, fix, nil), 1) end)}}
  end

  defp walk(tag, _fix, _key), do: tag

  # A compound at key `key` (its own fields already fixed).
  defp at(:block_state_field_names, key, fields) when key in @state_keys, do: state(fields)

  defp at(fix, key, fields) when key in ["TileEntityData", "minecraft:block_entity_data"],
    do: block_entity(fix, fields)

  defp at(:iron_chain, key, %{"Name" => {:string, name}} = fields) when key in @state_keys,
    do: %{fields | "Name" => {:string, chain(name)}}

  defp at(:stonecutter_recipes, "recipeBook", fields) do
    Map.new(fields, fn
      {name, {:list, {:string, recipes}}} when name in ["recipes", "toBeDisplayed"] ->
        {name, {:list, {:string, Enum.map(recipes, &renamed_recipe/1)}}}

      other ->
        other
    end)
  end

  defp at(:name_tag_attribute, _key, %{"attributes" => attributes} = fields),
    do: %{fields | "attributes" => rename_attribute(attributes, "id")}

  defp at(fix, "components", fields), do: components(fix, fields)
  defp at(fix, _key, %{"id" => {:string, _}} = fields), do: item(fix, fields)
  defp at(_fix, _key, fields), do: fields

  # An element of a list at key `key`: a chunk's block entities, a section's
  # block state palette (the biome palette holds strings).
  defp element(fix, "block_entities", fields), do: block_entity(fix, fields)
  defp element(:block_state_field_names, "palette", fields), do: state(fields)

  defp element(:iron_chain, "palette", %{"Name" => {:string, name}} = fields),
    do: %{fields | "Name" => {:string, chain(name)}}

  defp element(_fix, _key, fields), do: fields

  defp state(fields), do: fields |> rename("Name", "id") |> rename("Properties", "properties")

  defp block_entity(:sign_op_flag, %{"id" => {:string, id}} = fields)
       when id in ["minecraft:sign", "minecraft:hanging_sign"],
       do: Map.put(fields, "allow_op_features", {:byte, 1})

  defp block_entity(
         :pot_decorations_block_entity,
         %{"id" => {:string, "minecraft:decorated_pot"}} = fields
       ),
       do: Map.put(fields, "sherds", sherds(Map.get(fields, "sherds", {:list, {:end, []}})))

  defp block_entity(_fix, fields), do: fields

  defp components(:name_tag_attribute, %{"minecraft:attribute_modifiers" => modifiers} = fields),
    do: %{fields | "minecraft:attribute_modifiers" => rename_attribute(modifiers, "type")}

  defp components(:remove_bed_block_entity, fields) do
    if bed?(fields["minecraft:block_entity_data"]),
      do: Map.delete(fields, "minecraft:block_entity_data"),
      else: fields
  end

  defp components(:pot_decorations_component, fields) do
    case fields do
      %{"minecraft:pot_decorations" => value} ->
        %{fields | "minecraft:pot_decorations" => sherds(value)}

      _ ->
        fields
    end
  end

  defp components(:swing_animation_split, fields),
    do:
      component_ids(fields, "minecraft:swing_animation", [
        "minecraft:attack_animation",
        "minecraft:interact_animation"
      ])

  defp components(
         :trident_animation,
         %{
           "minecraft:consumable" =>
             {:compound, %{"animation" => {:string, "spear"}} = consumable}
         } = fields
       ) do
    consumable = %{consumable | "animation" => {:string, "trident"}}
    %{fields | "minecraft:consumable" => {:compound, consumable}}
  end

  defp components(:map_color_removal, fields),
    do: component_ids(fields, "minecraft:map_color", [])

  defp components(:remove_block_transformer, fields),
    do: Map.delete(fields, "minecraft:block_transformer")

  defp components(:default_sounds, fields) do
    fields
    |> named_sound("minecraft:equippable", "equip_sound", "minecraft:item.armor.equip_generic")
    |> named_sound("minecraft:equippable", "shearing_sound", "minecraft:item.shears.snip")
    |> named_sound("minecraft:consumable", "sound", "minecraft:entity.generic.eat")
  end

  defp components(_fix, fields), do: fields

  # `ExtraDataFixUtils.fixComponentsIds`: component `id` is each of `now`, with its value,
  # as one an item does without (`!id`) and as one its tooltip hides.
  defp component_ids(fields, id, now) do
    ids = &if(namespaced(&1) == id, do: now, else: [namespaced(&1)])

    fields =
      with %{"minecraft:tooltip_display" => {:compound, display}} <- fields,
           %{"hidden_components" => {:list, {:string, hidden}}} <- display do
        display = %{display | "hidden_components" => strings(Enum.flat_map(hidden, ids))}
        %{fields | "minecraft:tooltip_display" => {:compound, display}}
      else
        _ -> fields
      end

    for {name, value} <- fields, name <- renamed(name, ids), into: %{}, do: {name, value}
  end

  defp renamed("!" <> name, ids), do: Enum.map(ids.(name), &("!" <> &1))
  defp renamed(name, ids), do: ids.(name)

  defp named_sound(fields, component, key, sound) do
    case fields do
      %{^component => {:compound, value}} ->
        %{fields | component => {:compound, Map.put_new(value, key, {:string, sound})}}

      _ ->
        fields
    end
  end

  defp item(:iron_chain, %{"id" => {:string, id}} = fields),
    do: %{fields | "id" => {:string, chain(id)}}

  # Vanilla's villagers and falling blocks are among what has an `id`.
  defp item(:villager_data_finalized, %{"id" => {:string, id}} = fields)
       when id in ["minecraft:villager", "minecraft:zombie_villager"],
       do: Map.put(fields, "VillagerDataFinalized", {:byte, 1})

  defp item(:remove_bed_block_entity, %{"id" => {:string, "minecraft:falling_block"}} = fields) do
    if bed?(fields["TileEntityData"]), do: Map.delete(fields, "TileEntityData"), else: fields
  end

  defp item(
         :explorer_map_items,
         %{
           "id" => {:string, "minecraft:filled_map"},
           "components" => {:compound, %{"minecraft:map_decorations" => {:compound, marks}} = c}
         } = fields
       ) do
    type =
      case marks["+"] do
        {:compound, %{"type" => {:string, type}}} -> namespaced(type)
        _ -> nil
      end

    case @decoration_items[type] do
      nil ->
        fields

      {item, legacy} ->
        components =
          if translation_key(c["minecraft:item_name"]) == legacy,
            do: Map.delete(c, "minecraft:item_name"),
            else: c

        %{fields | "id" => {:string, item}, "components" => {:compound, components}}
    end
  end

  defp item(:explorer_map_rename, %{"id" => {:string, id}} = fields)
       when is_map_key(@renamed_items, id),
       do: %{fields | "id" => {:string, @renamed_items[id]}}

  defp item(
         :unfilled_buried_treasure_map,
         %{
           "id" => {:string, "minecraft:map"},
           "components" => {:compound, %{"minecraft:item_name" => name} = c}
         } = fields
       ) do
    if translation_key(name) == "filled_map.buried_treasure" do
      name = {:compound, %{"translate" => {:string, "item.minecraft.buried_treasure_map"}}}
      %{fields | "components" => {:compound, %{c | "minecraft:item_name" => name}}}
    else
      fields
    end
  end

  defp item(_fix, fields), do: fields

  ## Helpers

  # `MoveNoiseBiomesFix.collectStatusesToRerun`: those after `status` up to `target`, the
  # biomes in any case.
  defp again(status, target, again?) do
    {_, again} =
      Enum.reduce_while(@statuses, {false, []}, fn name, {collect, again} ->
        again =
          if collect or (again? and name == "minecraft:biomes"), do: [name | again], else: again

        {if(name == target, do: :halt, else: :cont), {collect or name == status, again}}
      end)

    Enum.reverse(again)
  end

  defp strings(names), do: Valimc.Data.NBT.list(for name <- names, do: {:string, name})

  defp fluid_ticks(fields, key) do
    with %{^key => {:list, {:compound, ticks}}} <- fields do
      ticks =
        for tick <- ticks do
          with %{"i" => {:string, name}} <- tick,
               do: %{tick | "i" => {:string, Map.get(@fluids, namespaced(name), name)}}
        end

      %{fields | key => {:list, {:compound, ticks}}}
    end
  end

  defp bed?({:compound, %{"id" => {:string, id}}}), do: namespaced(id) == "minecraft:bed"
  defp bed?(_), do: false

  # Recipe names are typed in the player's schema, so read with their namespace.
  defp renamed_recipe(name) do
    name = namespaced(name)
    Map.get(@renamed_recipes, name, name)
  end

  # A list of compounds that name an attribute at `key`.
  defp rename_attribute({:list, {:compound, entries}}, key) do
    entries =
      for entry <- entries do
        case entry do
          %{^key => {:string, "minecraft:nameplate_distance"}} ->
            %{entry | key => {:string, "minecraft:name_tag_distance"}}

          _ ->
            entry
        end
      end

    {:list, {:compound, entries}}
  end

  defp rename_attribute(other, _key), do: other

  # `PotDecorationsComponentUnflatteningFix.unpackList`: a list of item ids as
  # four sides; anything that is not a list stays. The ids are typed item
  # names, which vanilla's fixer reads namespaced (`""` is `minecraft:`), so
  # the empty id that would keep the list never reaches it.
  defp sherds(value) do
    case list_strings(value) do
      nil ->
        value

      ids ->
        ids = Enum.take(ids ++ List.duplicate("minecraft:brick", 4), 4)

        {:compound,
         Map.new(Enum.zip(@sherd_sides, ids), fn {side, id} ->
           {side, {:compound, %{"id" => {:string, id}}}}
         end)}
    end
  end

  # A list's entries as strings (bricks for entries that are not), or nil.
  defp list_strings({:list, {:string, values}}), do: Enum.map(values, &namespaced/1)

  defp list_strings({:list, {:compound, entries}}) do
    for entry <- entries do
      case entry do
        %{"" => {:string, id}} when map_size(entry) == 1 -> namespaced(id)
        _ -> "minecraft:brick"
      end
    end
  end

  defp list_strings({:list, {_type, values}}), do: Enum.map(values, fn _ -> "minecraft:brick" end)
  defp list_strings(_), do: nil

  # `ExtraDataFixUtils.getPlainTranslationKey`: a text component that is only
  # a translation key.
  defp translation_key({:compound, %{"translate" => {:string, key}} = fields})
       when map_size(fields) == 1,
       do: key

  defp translation_key(_), do: nil

  defp chain(name),
    do: if(namespaced(name) == "minecraft:chain", do: "minecraft:iron_chain", else: name)

  defp status_name(tag, default \\ "minecraft:empty")
  defp status_name({:string, name}, _default), do: namespaced(name)
  defp status_name(_, default), do: default

  defp terrain_status("minecraft:carvers"), do: "minecraft:terrain"
  defp terrain_status(status) when status in @intermediate, do: "minecraft:biomes"
  defp terrain_status(status), do: status

  # `NamespacedSchema.ensureNamespaced`: ids that parse as identifiers get the
  # `minecraft` namespace (the empty one too); others stay.
  defp namespaced(id) do
    cond do
      String.contains?(id, ":") -> id
      Regex.match?(~r/^[a-z0-9_.\/-]*$/, id) -> "minecraft:" <> id
      true -> id
    end
  end

  defp rename(fields, from, to) do
    case Map.pop(fields, from) do
      {nil, fields} -> fields
      {value, fields} -> Map.put(fields, to, value)
    end
  end

  # A list or array's numbers (`Dynamic.asStream`); nothing for other tags.
  # Mixed lists hold their elements in `{"": tag}` compounds, which vanilla
  # unwraps.
  defp elements({:list, {:compound, entries}}) do
    Enum.map(entries, fn
      %{"" => tag} = entry when map_size(entry) == 1 -> tag
      entry -> {:compound, entry}
    end)
  end

  defp elements({:list, {type, values}}), do: Enum.map(values, &{type, &1})
  defp elements({:byte_array, bytes}), do: for(<<b::signed-8 <- bytes>>, do: {:byte, b})
  defp elements({:int_array, bytes}), do: for(<<i::signed-32 <- bytes>>, do: {:int, i})
  defp elements({:long_array, bytes}), do: for(<<l::signed-64 <- bytes>>, do: {:long, l})
  defp elements(_), do: []

  @double_max 1.7976931348623157e308
  @float_max <<0x7F7FFFFF::32>>

  # `fixHeightValue`: Double.MAX_VALUE (no height) becomes Float.MAX_VALUE,
  # any other number its float; NaN is written as Java's canonical NaN.
  defp height({:float, <<_::1, 255::8, 0::23>> = infinity}), do: infinity
  defp height({:double, <<0::1, 2047::11, 0::52>>}), do: <<0x7F800000::32>>
  defp height({:double, <<1::1, 2047::11, 0::52>>}), do: <<0xFF800000::32>>
  defp height({type, <<_::1, 255::8, _::23>>}) when type == :float, do: <<0x7FC00000::32>>
  defp height({type, <<_::1, 2047::11, _::52>>}) when type == :double, do: <<0x7FC00000::32>>

  defp height(tag) do
    case number(tag) do
      nil -> @float_max
      value when value == @double_max -> @float_max
      value -> to_float32(value)
    end
  end

  defp number({type, value}) when type in [:byte, :short, :int, :long], do: value * 1.0
  defp number({:float, <<value::float-32>>}), do: value
  defp number({:double, <<value::float-64>>}), do: value
  defp number(_), do: nil

  # Java's `d2f`: round to nearest, infinity beyond the float range.
  defp to_float32(value) do
    <<value::float-32>>
  rescue
    ArgumentError -> if value > 0, do: <<0x7F800000::32>>, else: <<0xFF800000::32>>
  end
end
