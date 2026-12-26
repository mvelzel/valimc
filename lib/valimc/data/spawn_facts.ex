defmodule Valimc.Data.SpawnFacts do
  @moduledoc """
  What natural spawning reads beyond the block and entity facts (VMC-042a),
  from one generated table (`priv/registry/spawn_facts.json`,
  `NaturalSpawnOracle facts`): each spawning type's spawn box, the block tag it is
  immune to, its pack limits, whether it is a pathfinder and breathes under
  water, and per block state its `isValidSpawn` kind and the spawn rules'
  block tests.

  `native/4` assembles the term the spawn kernel installs, joining the
  entity facts (category, size, flags, placement) and the caller's biome
  registry ids, tags and what spawns in each (VMC-008c7).
  """
  use Valimc.Data.Facts, "registry/spawn_facts.json"
  alias Valimc.Data.EntityTypes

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
  `dimension_types` the dimensions to their types (`Valimc.Data.Environment`), and
  `spawns` each dimension to what spawns there by biome id, the `turns` one after another
  that its timelines have it in (`Valimc.World.Attributes.turns/4`).
  """
  def native(biome_ids, dimension_types, spawns, tags) do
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

    # Dimensions mostly have the same.
    listed = spawns |> Map.values() |> Enum.concat() |> Enum.uniq()
    numbers = listed |> Enum.with_index() |> Map.new()

    %{
      "categories" => categories,
      "types" => types,
      "biomes" => Map.new(biome_ids, fn {name, id} -> {name, %{"id" => id}} end),
      "mobs" => Enum.map(listed, &mobs/1),
      "biome_tags" => tags["minecraft:worldgen/biome"],
      "dimensions" =>
        Map.new(dimension_types, fn {dimension, type} ->
          {dimension,
           %{
             "monster_light" => type["monster_spawn_light_level"],
             "block_light_limit" => type["monster_spawn_block_light_limit"],
             "ambient_light" => type["ambient_light"],
             "ceiling" => type["has_ceiling"],
             "mobs" => Enum.map(spawns[dimension], &numbers[&1])
           }}
        end),
      "states" => facts["states"]
    }
  end

  defp mobs(by_biome) do
    for {id, spawns} <- by_biome do
      by_category =
        Map.new(spawns["spawns_by_category"], fn {category, list} ->
          {category, Enum.map(list, &[&1["type"], &1["weight"], &1["count"]])}
        end)

      costs =
        Map.new(spawns["spawn_costs"], fn {type, cost} ->
          {type, [cost["energy_budget"], cost["charge"]]}
        end)

      [id, by_category, costs]
    end
  end
end
