defmodule Valimc.Protocol.DamageTypes do
  @moduledoc """
  Damage types by name (`:fall`, `:in_fire`, ...): their registry ids and
  their tags (`:is_fire`, `:bypasses_armor`, ...), from the generated
  registries and tags. Rules ask a type's tags instead of listing types.
  """
  use Valimc.Data.Tags
  alias Valimc.Protocol.Data

  @ids Data.registries()["minecraft:damage_type"]
       |> Enum.with_index()
       |> Map.new(fn {"minecraft:" <> name, id} -> {String.to_atom(name), id} end)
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

  def known?(type), do: Map.has_key?(@ids, type)

  @doc "The registry id of a damage type; an unknown type raises."
  def id(type), do: Map.fetch!(@ids, type)

  @doc "Whether damage type `type` has tag `tag` (an unknown tag raises)."
  def tag?(type, tag), do: MapSet.member?(Map.fetch!(tagged_types(), tag), id(type))

  @doc "The names of the tags damage type `type` has (`minecraft:is_fire`)."
  def tags(type) do
    id = id(type)

    for {tag, ids} <- Map.get(Valimc.Data.Tags.current(), "minecraft:damage_type", %{}),
        id in ids,
        do: tag
  end
end
