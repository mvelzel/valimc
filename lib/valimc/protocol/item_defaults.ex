defmodule Valimc.Protocol.ItemDefaults do
  @moduledoc """
  The components items have by themselves, whose bytes name elements of registries by
  vanilla's ids, under the ids that data packs leave them (VMC-008c1).
  """
  alias Valimc.Data.{Registries, Tags}
  alias Valimc.Protocol.Wire

  # Which registry a component's id is of, and by how much a holder's is higher.
  @held %{
    "minecraft:block_transformer" => {"minecraft:block_transformer", 0},
    "minecraft:chicken/variant" => {"minecraft:chicken_variant", 0},
    "minecraft:damage_type" => {"minecraft:damage_type", 0},
    "minecraft:instrument" => {"minecraft:instrument", 1},
    "minecraft:jukebox_playable" => {"minecraft:jukebox_song", 1},
    "minecraft:provides_pottery_pattern" => {"minecraft:decorated_pot_pattern", 0},
    "minecraft:provides_trim_material" => {"minecraft:trim_material", 1}
  }

  @doc "`defaults`, `%{item id => %{values, identities, present}}` as vanilla has them, under `tags`."
  def under(defaults, tags) do
    held =
      for {component, {registry, _}} = held <- @held,
          Registries.names(tags, registry) != Registries.vanilla(registry),
          into: %{},
          do: {component, elem(held, 1)}

    if held == %{},
      do: defaults,
      else: Map.new(defaults, fn {id, item} -> {id, item(item, held, tags)} end)
  end

  defp item(item, held, tags) do
    Enum.reduce(held, item, fn {component, {registry, more}}, item ->
      case item.values do
        %{^component => bytes} ->
          {number, <<>>} = Wire.take_varint(bytes)
          name = Registries.name(Tags.vanilla(), registry, number - more)

          id =
            Registries.id(tags, registry, name) ||
              raise "An item needs #{name} of the registry #{registry}, which no data pack has"

          bytes = Wire.varint(id + more)

          %{
            item
            | values: %{item.values | component => bytes},
              identities: %{item.identities | component => bytes}
          }

        _ ->
          item
      end
    end)
  end
end
