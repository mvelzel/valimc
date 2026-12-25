defmodule Valimc.Data.SpawnFacts do
  @moduledoc """
  What natural spawning reads beyond the block and entity facts (VMC-042a),
  from one generated table (`priv/registry/spawn_facts.json`,
  `NaturalSpawnOracle facts`): every biome's natural spawns (type, weight,
  count provider), spawn costs and creature probability at generation, whether
  a raid may start in each dimension and its timeline tracks (the sky light level, the
  surface slime chance), each spawning type's spawn box, the block tag it is
  immune to, its pack limits, whether it is a pathfinder and breathes under
  water, and per block state its `isValidSpawn` kind and the spawn rules'
  block tests.

  `native/2` assembles the term the spawn kernel installs, joining the
  entity facts (category, size, flags, placement) and the caller's biome
  registry ids and tags.
  """
  use Valimc.Data.Facts, "registry/spawn_facts.json"
  alias Valimc.Data.EntityTypes

  @dimensions @facts["dimensions"]

  @doc "A dimension's spawn facts (string keys), or nil."
  def dimension(name), do: @dimensions[name]

  @doc """
  Whether a raid may start in dimension type `name` (its `can_start_raid`
  attribute, VMC-044e1; no vanilla biome changes it).
  """
  def can_start_raid?(name), do: get_in(@dimensions, [name, "can_start_raid"]) != false

  @valid_spawn Base.decode16!(@facts["states"]["valid_spawn"], case: :lower)

  @doc """
  Whether type `type` may spawn on `state` (`BlockState.isValidSpawn`), for a
  type no block singles out: every type may (1), or what fire cannot hurt (4).
  """
  def valid_spawn?(state, type) do
    case :binary.at(@valid_spawn, state) do
      1 -> true
      4 -> EntityTypes.fetch(type).fire_immune
      _ -> false
    end
  end

  @doc """
  The kernel's facts under `tags`: `biome_ids` maps biome names to registry ids,
  `dimension_types` the dimensions to their types (`Valimc.Data.Environment`).
  """
  def native(biome_ids, dimension_types, tags) do
    facts = Valimc.Data.TagFacts.read!("registry/spawn_facts.json", tags)

    categories =
      for name <-
            ~w(monster creature ambient axolotls underground_water_creature water_creature water_ambient misc),
          into: %{},
          do: {name, EntityTypes.category(String.to_atom(name))}

    types =
      for {name, spawn} <- facts["types"], facts = EntityTypes.fetch(name), into: %{} do
        {name,
         Map.merge(spawn, %{
           "id" => facts.id,
           "category" => Atom.to_string(facts.category),
           "width" => facts.width,
           "height" => facts.height,
           "fire_immune" => facts.fire_immune,
           "spawn_far" => facts.spawn_far,
           "summonable" => facts.summonable,
           "peaceful" => facts.peaceful,
           "spawn_placement" => facts.spawn_placement && Atom.to_string(facts.spawn_placement),
           "spawn_heightmap" => facts.spawn_heightmap
         })}
      end

    biomes =
      for {name, biome} <- @facts["biomes"],
          into: %{},
          do: {name, Map.put(biome, "id", Map.fetch!(biome_ids, name))}

    %{
      "categories" => categories,
      "types" => types,
      "biomes" => biomes,
      "biome_tags" => tags["minecraft:worldgen/biome"],
      "dimensions" =>
        Map.new(dimension_types, fn {dimension, type} ->
          {dimension,
           %{
             "monster_light" => type["monster_spawn_light_level"],
             "block_light_limit" => type["monster_spawn_block_light_limit"],
             "ambient_light" => type["ambient_light"],
             "ceiling" => type["has_ceiling"]
           }}
        end),
      "states" => facts["states"]
    }
  end
end
