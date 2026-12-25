defmodule Valimc.Protocol.Registries do
  @moduledoc """
  Registry entries and tags that command arguments resolve (VMC-053), from the
  generated block, item, entity, effect, attribute and synchronized registry facts.
  """
  use Valimc.Data.Facts, "protocol/attributes.json"
  alias Valimc.Data.VillageFacts
  alias Valimc.Protocol.Data

  @attributes MapSet.new(Map.keys(@facts))
  @entity_types Valimc.Data.EntityTypes.names()
  @effects for id <- 0..(Valimc.Data.EffectTypes.count() - 1),
               into: MapSet.new(),
               do: Valimc.Data.EffectTypes.name(id)

  @fluids {"minecraft:empty", "minecraft:flowing_water", "minecraft:water",
           "minecraft:flowing_lava", "minecraft:lava"}

  @doc "Whether `id` (`namespace:path`) names an entry of `registry`."
  def entry?("minecraft:block", "minecraft:" <> name), do: Valimc.Data.Blocks.id(name) != nil
  def entry?("minecraft:block", _), do: false
  def entry?("minecraft:item", id), do: item_id(id) != nil
  def entry?("minecraft:entity_type", id), do: MapSet.member?(@entity_types, id)
  def entry?("minecraft:mob_effect", id), do: MapSet.member?(@effects, id)
  def entry?("minecraft:attribute", id), do: MapSet.member?(@attributes, id)

  def entry?("minecraft:game_event", "minecraft:" <> name),
    do: Enum.any?(Valimc.Data.GameEvents.names(), &(Atom.to_string(&1) == name))

  def entry?("minecraft:game_event", _), do: false
  def entry?("minecraft:fluid", id), do: id in Tuple.to_list(@fluids)
  def entry?("minecraft:point_of_interest_type", id), do: is_map_key(VillageFacts.pois(), id)
  def entry?(registry, id), do: Data.find_registry_id(registry, id) != nil

  def component?(id), do: Valimc.Data.ComponentTypes.id(id) != nil

  def item_id(id) do
    Valimc.Protocol.ItemTypes.id(id)
  rescue
    _ -> nil
  end

  @doc """
  The member ids of tag `id` in `registry`, or nil when no such tag exists. Points
  of interest are members by name.
  """
  def tag("minecraft:point_of_interest_type", id), do: VillageFacts.poi_tag(id)

  def tag(registry, id), do: get_in(Data.tags(), [registry, id])

  @doc "`tags`, `%{tag => entries}` of `registry`, with the entries' names for their ids."
  def named(registry, tags) do
    Map.new(tags, fn {tag, entries} ->
      {tag, Enum.map(entries, &if(is_integer(&1), do: name(registry, &1), else: &1))}
    end)
  end

  defp name("minecraft:item", id), do: Valimc.Protocol.ItemTypes.item(id)["name"]
  defp name("minecraft:block", id), do: "minecraft:" <> Valimc.Data.Blocks.name(id)
  defp name("minecraft:entity_type", id), do: Valimc.Data.EntityTypes.name(id)
  defp name("minecraft:potion", id), do: Valimc.Data.PotionTypes.name(id)

  defp name("minecraft:fluid", id), do: elem(@fluids, id)

  defp name(registry, id), do: Data.registry_name(registry, id)

  @doc "The member ids of tag `id` in `registry`; none when no such tag exists."
  def members(registry, id), do: tag(registry, id) || []
end
