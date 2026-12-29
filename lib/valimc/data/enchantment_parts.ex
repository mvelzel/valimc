defmodule Valimc.Data.EnchantmentParts do
  @moduledoc """
  The parts of enchantments' effects that are not the enchantment engine's: what they do with
  blocks, which the block rules know, and particles, which only clients know. The engine names
  each by its number. So are the requirements, those of which it does not read are questions
  that `Valimc.Commands.LootData.Requirements` answers (VMC-008c7).
  """
  alias Valimc.Data.TagFacts

  @blocks ~w(minecraft:replace_block minecraft:replace_disk minecraft:set_block_properties)

  @doc """
  With `tags` in force: `enchantments`, the definitions (`registry/enchantments.json`) with a
  number for each such part, and the parts in order: `placers`, the effects on blocks,
  `explosions`, those that explode, `particles`, and `requirements`, each condition of those.
  A sulfur cube archetype's effects on the blocks about it are the same sort: each is there as
  an enchantment `sulfur_cube_archetype/NAME` would be, on what a cube holds.
  """
  def read!(tags) do
    enchantments =
      Map.merge(
        TagFacts.read!("registry/enchantments.json", tags)["enchantments"],
        archetypes(tags)
      )

    parts = %{placers: [], explosions: [], particles: [], requirements: []}
    {enchantments, parts} = numbered(enchantments, parts)

    %{
      enchantments: enchantments,
      placers: Enum.reverse(parts.placers),
      explosions: Enum.reverse(parts.explosions),
      particles: Enum.reverse(parts.particles),
      requirements: Enum.reverse(parts.requirements)
    }
  end

  defp archetypes(tags) do
    cubes = TagFacts.read!("registry/ai_facts.json", tags)["sulfur_cube_archetypes"]["archetypes"]

    for %{"name" => name, "location_based_effects" => [_ | _] = effects} <- cubes, into: %{} do
      effects = %{"minecraft:location_changed" => effects}

      {"sulfur_cube_archetype/" <> name,
       %{"slots" => ["body"], "max_level" => 1, "effects" => effects}}
    end
  end

  defp numbered(%{"type" => type} = effect, parts) when type in @blocks do
    {number, parts} = part(parts, :placers, effect)
    {Map.put(effect, "placer", number), parts}
  end

  defp numbered(%{"type" => "minecraft:explode"} = effect, parts) do
    {number, parts} = part(parts, :explosions, effect)
    {Map.put(effect, "explosion", number), parts}
  end

  defp numbered(%{"type" => "minecraft:spawn_particles"} = effect, parts) do
    {number, parts} = part(parts, :particles, effect["particle"])
    {%{effect | "particle" => number}, parts}
  end

  defp numbered(%{} = map, parts) do
    {pairs, parts} =
      Enum.map_reduce(map, parts, fn
        {"requirements", condition}, parts ->
          {condition, parts} = condition(condition, parts)
          {{"requirements", condition}, parts}

        {key, value}, parts ->
          {value, parts} = numbered(value, parts)
          {{key, value}, parts}
      end)

    {Map.new(pairs), parts}
  end

  defp numbered(list, parts) when is_list(list), do: Enum.map_reduce(list, parts, &numbered/2)
  defp numbered(value, parts), do: {value, parts}

  # A condition and those in it.
  defp condition(%{} = condition, parts) do
    {number, parts} = part(parts, :requirements, condition)

    {pairs, parts} =
      Enum.map_reduce(condition, parts, fn
        {key, value}, parts when key in ["term", "terms"] ->
          {value, parts} = condition(value, parts)
          {{key, value}, parts}

        pair, parts ->
          {pair, parts}
      end)

    {pairs |> Map.new() |> Map.put("asked", number), parts}
  end

  defp condition(list, parts) when is_list(list), do: Enum.map_reduce(list, parts, &condition/2)
  defp condition(value, parts), do: {value, parts}

  defp part(parts, kind, part), do: {length(parts[kind]), Map.update!(parts, kind, &[part | &1])}
end
