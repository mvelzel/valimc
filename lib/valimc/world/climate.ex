defmodule Valimc.World.Climate do
  @moduledoc """
  Precipitation at a block, vanilla's `Biome.getPrecipitationAt` (VMC-077e):
  none for a biome without precipitation, else snow below temperature 0.15 and
  rain above. The base temperature and `frozen` modifier come from the biome
  registry facts (`priv/worldgen/biomes.json`, the generator's own, and those of the
  world's packs); the temperature at the block (frozen-ocean patches, cooling above the snow line)
  is the native `Biome.getTemperature`.
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{Facts, Registries, TagFacts}
  alias Valimc.Native

  @registry "minecraft:worldgen/biome"

  tagged climates(tags) do
    biomes = TagFacts.read!("worldgen/biomes.json", tags)

    for name <- Registries.names(tags, @registry), biome = biomes[name] do
      {biome["temperature"] * 1.0, biome["temperature_modifier"] == "frozen",
       biome["has_precipitation"]}
    end
    |> List.to_tuple()
  end

  # `BuiltInRegistries.getOrThrow`: no world without it.
  tagged plains_id(tags) do
    Registries.id(tags, @registry, "minecraft:plains") ||
      raise "Missing element minecraft:plains of the registry minecraft:worldgen/biome"
  end

  @doc "The id of plains, which a chunk without biomes is all of."
  def plains, do: plains_id()

  @doc """
  Every biome by id as the block rules read it: `[temperature, frozen modifier?,
  precipitation?, whether fire dies sooner there]`.
  """
  def native(tags) do
    biomes = TagFacts.read!("worldgen/biomes.json", tags)
    burnout = Facts.read!("physics/fire.json")["increased_burnout"]

    for name <- Registries.names(tags, @registry), biome = biomes[name] do
      [
        biome["temperature"] * 1.0,
        biome["temperature_modifier"] == "frozen",
        biome["has_precipitation"],
        name in burnout
      ]
    end
  end

  @doc "`:none`, `:rain` or `:snow` at `position` in biome `id` under a generator with `sea_level`."
  def precipitation(id, {x, y, z}, sea_level) do
    {temperature, frozen, wet} = elem(climates(), id)

    cond do
      not wet ->
        :none

      elem(Native.biome_temperature(temperature, frozen, x, y, z, sea_level), 1) < 0.15 ->
        :snow

      true ->
        :rain
    end
  end

  @doc "The native `Biome.getTemperature` at `position` in biome `id`."
  def temperature(id, {x, y, z}, sea_level) do
    {temperature, frozen, _} = elem(climates(), id)
    elem(Native.biome_temperature(temperature, frozen, x, y, z, sea_level), 1)
  end
end
