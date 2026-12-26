defmodule Valimc.Protocol.DamageTypes do
  @moduledoc """
  Damage types and their tags (`:is_fire`, `:bypasses_armor`, ...), from the generated
  registries and facts or a world's data packs. Rules ask a type's tags instead of
  listing types.

  A type goes by its name as an atom, vanilla's without its namespace (`:fall`,
  `:in_fire`) and a pack's own with it (`:"pack:laser"`): a world has as many as its
  packs had when it started.
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{Facts, Registries, TagFacts}

  @registry "minecraft:damage_type"
  @file_name "registry/combat_facts.json"
  @external_resource Facts.path(@file_name)

  tagged facts(tags) do
    for {name, row} <- TagFacts.read!(@file_name, tags)["damage_types"], into: %{} do
      {name |> String.replace_prefix("minecraft:", "") |> String.to_atom(),
       %{
         id: Registries.id(tags, @registry, name),
         message_id: row["message_id"],
         scaling: String.to_atom(row["scaling"]),
         exhaustion: row["exhaustion"],
         sound: row["sound"],
         death_message: String.to_atom(row["death_message_type"])
       }}
    end
  end

  # Vanilla's tags, empty where packs leave one out, and those packs add by name.
  tagged(tagged_types(tags),
    do:
      Valimc.Data.Tags.sets(tags, "damage_type", fn
        "minecraft:" <> tag = id ->
          if is_map_key(Valimc.Data.Tags.vanilla()["minecraft:damage_type"], id),
            do: String.to_atom(tag),
            else: id

        id ->
          id
      end)
  )

  def known?(type), do: is_map_key(facts(), type)

  @doc "The type a registry name stands for (`minecraft:fall`); an unknown one raises."
  def named(name) do
    type = name |> String.replace_prefix("minecraft:", "") |> String.to_existing_atom()
    id(type)
    type
  end

  @doc "What the registry says of a type; an unknown type raises."
  def fact(type), do: Map.fetch!(facts(), type)

  @doc "The registry id of a damage type; an unknown type raises."
  def id(type), do: fact(type).id

  @doc "The type of registry id `id`."
  def type(id), do: Enum.find_value(facts(), fn {type, fact} -> fact.id == id && type end)

  @doc "The registry name of a damage type (`minecraft:fall`)."
  def name(type) do
    name = Atom.to_string(type)
    if String.contains?(name, ":"), do: name, else: "minecraft:" <> name
  end

  @doc "Whether damage type `type` has tag `tag` (an unknown tag raises)."
  def tag?(type, tag), do: MapSet.member?(Map.fetch!(tagged_types(), tag), id(type))

  @doc "The names of the tags damage type `type` has (`minecraft:is_fire`)."
  def tags(type) do
    id = id(type)

    for {tag, ids} <- Map.get(Valimc.Data.Tags.current(), @registry, %{}),
        id in ids,
        do: tag
  end
end
