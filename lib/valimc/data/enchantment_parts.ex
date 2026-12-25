defmodule Valimc.Data.EnchantmentParts do
  @moduledoc """
  The parts of enchantments' effects that are not the enchantment engine's: what they do with
  blocks, which the block rules know, and particles, which only clients know. The engine names
  each by its number.
  """
  alias Valimc.Data.TagFacts

  @blocks ~w(minecraft:replace_block minecraft:replace_disk minecraft:set_block_properties)

  @doc """
  With `tags` in force: `enchantments`, the definitions (`registry/enchantments.json`) with a
  number for each such part, and the parts in order: `placers`, the effects on blocks,
  `explosions`, those that explode, and `particles`.
  """
  def read!(tags) do
    enchantments = TagFacts.read!("registry/enchantments.json", tags)["enchantments"]
    {enchantments, parts} = numbered(enchantments, %{placers: [], explosions: [], particles: []})

    %{
      enchantments: enchantments,
      placers: Enum.reverse(parts.placers),
      explosions: Enum.reverse(parts.explosions),
      particles: Enum.reverse(parts.particles)
    }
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
      Enum.map_reduce(map, parts, fn {key, value}, parts ->
        {value, parts} = numbered(value, parts)
        {{key, value}, parts}
      end)

    {Map.new(pairs), parts}
  end

  defp numbered(list, parts) when is_list(list), do: Enum.map_reduce(list, parts, &numbered/2)
  defp numbered(value, parts), do: {value, parts}

  defp part(parts, kind, part), do: {length(parts[kind]), Map.update!(parts, kind, &[part | &1])}
end
