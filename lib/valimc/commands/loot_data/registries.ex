defmodule Valimc.Commands.LootData.Registries do
  @moduledoc """
  The names loot data takes from vanilla's registries, and the members of their
  tags in the order vanilla keeps them, which a random choice goes by.
  """
  alias Valimc.Commands.LootData.Fields
  alias Valimc.Data.{Blocks, BuiltinRegistries, EffectTypes, EntityTypes, Facts, PotionTypes}
  alias Valimc.Protocol.Data, as: Registry
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @fluids ~w(minecraft:empty minecraft:flowing_water minecraft:water minecraft:flowing_lava
             minecraft:lava)

  @doc "Whether `registry` has the element `id`."
  def known?("minecraft:item", id), do: ItemTypes.known?(id)
  def known?("minecraft:block", "minecraft:" <> name), do: Blocks.id(name) != nil
  def known?("minecraft:block", _id), do: false
  def known?("minecraft:entity_type", id), do: MapSet.member?(EntityTypes.names(), id)
  def known?("minecraft:mob_effect", id), do: EffectTypes.known?(id)
  def known?("minecraft:potion", id), do: PotionTypes.find(id) != nil
  def known?("minecraft:data_component_type", id), do: ItemStack.codec(id) != nil
  def known?("minecraft:fluid", id), do: id in @fluids

  # The client is not told of structures, only their tags are known.
  def known?("minecraft:worldgen/structure", _id), do: true

  def known?(registry, id) do
    if BuiltinRegistries.registry?(registry),
      do: BuiltinRegistries.id(registry, id) != nil,
      else: Registry.find_registry_id(registry, id) != nil
  end

  @doc "All names of a registry, in order."
  def names("minecraft:potion"),
    do: for(id <- 0..(PotionTypes.count() - 1), do: PotionTypes.name(id))

  @doc "The name `tag` holds, of an element there is."
  def name!(tag, registry) do
    id = Fields.id!(tag)

    if known?(registry, id),
      do: id,
      else: Fields.refuse!("there is no #{Fields.short(registry)} #{id}")
  end

  @doc "The names a set of elements stands for: a tag, a name or a list of names."
  def set!({:string, "#" <> name}, registry) do
    id = Fields.id!({:string, name})
    tag(registry, id) || Fields.refuse!("there is no tag #{id}")
  end

  def set!({:string, _} = tag, registry), do: [name!(tag, registry)]
  def set!(tag, registry), do: Fields.list!(tag, &name!(&1, registry))

  @doc "The members of the tag `id`, or nil."
  def tag(registry, id) do
    case facts().tags[registry] do
      nil ->
        with ids when ids != nil <- Registry.tags()[registry][id],
             do: Enum.map(ids, &member(registry, &1))

      tags ->
        tags[id]
    end
  end

  defp member("minecraft:block", id), do: "minecraft:" <> Blocks.name(id)
  defp member("minecraft:fluid", id), do: Enum.at(@fluids, id)
  defp member("minecraft:potion", id), do: PotionTypes.name(id)
  defp member(registry, id), do: Registry.registry_name(registry, id)

  @doc "What the loot facts say of an enchantment: its items, levels and costs."
  def enchantment(id), do: facts().enchantments[id]

  @doc "The names of all enchantments, in order."
  def enchantments, do: facts().order

  @doc "Whether an effect works at once."
  def instant?(effect), do: effect in facts().instant

  @doc "Vanilla's own predicates and numbers, JSON by kind and name."
  def elements, do: facts().elements

  defp facts do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        facts = Facts.read!("loot/registries.json")

        kept = %{
          tags: facts["tags"],
          enchantments: Map.new(facts["enchantments"], &{&1["id"], &1}),
          order: Enum.map(facts["enchantments"], & &1["id"]),
          instant: facts["instantaneous_effects"],
          elements: %{
            predicate: facts["predicates"],
            int: facts["int_providers"] || %{},
            float: facts["float_providers"] || %{}
          }
        }

        :persistent_term.put(__MODULE__, kept)
        kept

      kept ->
        kept
    end
  end
end
