defmodule Valimc.Blocks.Transformers do
  @moduledoc """
  Block transformers (VMC-039a, `BlockTransformer.transformBlock`): hoes till, shovels
  flatten paths, axes strip, scrape and unwax, and an item with the component
  `block_transformer` does what a pack's says (VMC-008c6). The block rules apply an
  entry (`valimc_core::rules::transform`); this module says which transformer an item
  carries and what an applied entry does beyond the block: its sound, particles (a
  level event), the item's wear or use, and its loot (a block-interaction loot table:
  rooted dirt's hanging roots, VMC-039b) and how that pops.

  Transformers are in the form of their files (`priv/physics/block_transformers.json`,
  from GrowthOracle), and go by their network ids.
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{EnchantmentParts, Facts, Registries, TagFacts}
  alias Valimc.Protocol.ItemStack

  @registry "minecraft:block_transformer"
  @providers "minecraft:worldgen/block_state_provider"
  @particles %{"none" => 0, "wax_on" => 3003, "wax_off" => 3004, "scrape" => 3005}

  tagged entries(tags) do
    transformers =
      TagFacts.read!("physics/block_transformers.json", tags)["transformers"]

    Registries.names(tags, @registry)
    |> Enum.map(fn name ->
      transformers[name]
      |> Enum.map(fn entry ->
        %{
          sound: entry["sound"] && Registries.sound(entry["sound"]),
          particle: Map.fetch!(@particles, entry["particle"] || "none"),
          consume: entry["consume_on_use"] != false,
          damage: entry["item_damage_per_use"] || 0,
          loot: entry["loot"],
          drop: entry["drop_strategy"] || "from_middle",
          type: entry["transform_type"] || "single_block"
        }
      end)
      |> List.to_tuple()
    end)
    |> List.to_tuple()
  end

  @doc "The transformer an item stack carries (its index), or nil."
  def tool(%ItemStack{} = stack) do
    with name when is_binary(name) <- ItemStack.component(stack, @registry),
         do: id(name)
  end

  def tool(_), do: nil

  @doc "The index of the transformer `name`, or nil."
  def id(name), do: Registries.id(@registry, name)

  @doc """
  Entry `index` of transformer `tool`: its sound (or nil), particle, consumption,
  damage, loot table (or nil), drop strategy (`"clicked_face"`,
  `"from_middle"`) and type (`"copper_chest"` also sends its particles to a
  joined chest's other half, VMC-032c4).
  """
  def entry(tool, index), do: entries() |> elem(tool) |> elem(index)

  @doc "What the block rules read: the transformers in order and the state providers there are."
  def native_facts(tags) do
    transformers =
      TagFacts.read!("physics/block_transformers.json", tags)["transformers"]

    %{
      "transformers" =>
        for(name <- Registries.names(tags, @registry), do: native(transformers[name], tags)),
      "providers" => providers(tags)
    }
  end

  @doc "What enchantments do with blocks, for the block rules, and the state providers there are."
  def placers(tags) do
    %{
      "placers" => native(EnchantmentParts.read!(tags).placers, tags),
      "providers" => providers(tags)
    }
  end

  defp providers(tags) do
    Facts.read!("worldgen/block_state_providers.json")
    |> Map.merge(
      Map.new(Registries.elements(tags, @providers), fn {name, e} -> {name, e.facts} end)
    )
    |> Map.new(fn {name, form} -> {name, native(form, tags)} end)
  end

  # Biomes by their ids, and seeds too long for a number of the kernel's as text.
  defp native(%{"type" => "minecraft:matching_biomes", "biomes" => biomes} = form, tags) do
    ids =
      case biomes do
        "#" <> tag ->
          tags["minecraft:worldgen/biome"][tag] || []

        names ->
          for name <- List.wrap(names), do: Registries.id(tags, "minecraft:worldgen/biome", name)
      end

    %{form | "biomes" => ids}
  end

  defp native(%{} = form, tags) do
    Map.new(form, fn
      {"seed", seed} -> {"seed", Integer.to_string(seed)}
      {key, value} -> {key, native(value, tags)}
    end)
  end

  defp native(list, tags) when is_list(list), do: Enum.map(list, &native(&1, tags))
  defp native(value, _tags), do: value
end
