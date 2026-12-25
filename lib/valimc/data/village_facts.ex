defmodule Valimc.Data.VillageFacts do
  @moduledoc """
  What the Elixir side reads of the village's facts (`village_facts.json`,
  `VillageOracle facts`, VMC-044a1): the POI types with their block states,
  tickets and tags, and the villager types and professions by name. Native
  villagers read the whole file (`Valimc.Entity.MobFacts`).
  """
  use Valimc.Data.Facts, "registry/village_facts.json"
  use Valimc.Data.Tags

  @pois Map.new(@facts["poi_types"], fn {name, t} ->
          {name, %{states: t["states"], max_tickets: t["max_tickets"]}}
        end)
  @professions MapSet.new(@facts["professions"], & &1["name"])
  @types MapSet.new(@facts["villager_types"], & &1["name"])

  tagged(village(tags),
    do: MapSet.new(Valimc.Data.TagFacts.names(tags, "point_of_interest_type", "village"))
  )

  tagged(poi_tags(tags),
    do:
      Map.new(Map.get(tags, "minecraft:point_of_interest_type", %{}), fn {tag, ids} ->
        registry = "minecraft:point_of_interest_type"
        names = Enum.map(ids, &Valimc.Data.TagFacts.name(tags, registry, &1))
        {tag, Enum.sort(names)}
      end)
  )

  @doc "The POI types in tag `id`, or nil when no such tag exists."
  def poi_tag(id), do: poi_tags()[id]

  @doc "The POI types by name: `%{states, max_tickets}`."
  def pois, do: @pois

  @doc "The POI types tagged `minecraft:village` (`PoiTypeTags.VILLAGE`)."
  def village_pois, do: village()

  @doc "Whether `name` is a villager type."
  def type?(name), do: MapSet.member?(@types, name)

  @doc "Whether `name` is a profession."
  def profession?(name), do: MapSet.member?(@professions, name)
end
