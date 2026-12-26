defmodule Valimc.Worldgen.Locate do
  @moduledoc """
  Vanilla's `ChunkGenerator.findNearestMapStructure` in a dimension of the
  current world (`Native.worldgen_structure_locate`, up to 100 grid rings),
  as a generation pool job, never the caller's own dirty call. `/locate
  structure` (VMC-053o), eyes of ender (VMC-026d) and dolphins ask it.
  """

  @doc """
  The nearest start of the structures `members` from block `pos` in
  `dimension`: `{:ok, {x, y, z, id}}` or `{:ok, nil}`. A world created without
  structures (`generate-structures`) is `{:error, :no_structures}`, a
  dimension without noise generation `{:error, :flat}`, a failed search
  `{:error, reason}`. `radius` is the number of placement-grid rings, at
  most 100 (the default); dolphins use 50. An explorer map's search passes
  the starts other maps lead to, `known` (`[{structure, chunk}]`): it finds
  neither those nor the one `pos` is in.
  """
  def nearest(dimension, members, {_, _, _} = pos, radius \\ 100, known \\ nil)
      when is_integer(radius) and radius in 0..100 do
    world = Valimc.World.Spec.current()

    with true <- Valimc.World.Spec.structures?(world) || {:error, :no_structures},
         {:ok, %{kind: :noise} = spec} <- Valimc.World.Spec.generation(world, dimension) do
      search = fn ->
        {:ok, state} =
          Valimc.Worldgen.Generator.worldgen(spec.seed, spec.noise_settings, spec.facts)

        Valimc.Native.worldgen_structure_locate(
          state,
          spec.biome_source,
          members,
          pos,
          radius,
          known
        )
      end

      case Valimc.Worldgen.Pool.run(search, 50_000) do
        {:ok, {:ok, found}} -> {:ok, found}
        {:ok, other} -> {:error, other}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :no_structures} -> {:error, :no_structures}
      _ -> {:error, :flat}
    end
  end

  @doc """
  The nearest of the biomes `names` as `/locate biome` looks for them
  (`BiomeSource.findClosestBiome3d`, VMC-060b1): `{:ok, {x, y, z, name}}`,
  `{:ok, nil}` or `{:error, reason}`. Where one biome is everywhere, a flat
  world's or a single-biome world's, it is `pos` itself, inside the world.
  """
  def biome(dimension, names, pos) do
    case Valimc.World.Spec.generation(Valimc.World.Spec.current(), dimension) do
      {:ok, %{kind: :noise, biome_source: "fixed:" <> biome}} ->
        {:ok, everywhere(dimension, biome, names, pos)}

      {:ok, %{kind: :noise} = spec} ->
        search = fn ->
          {:ok, state} =
            Valimc.Worldgen.Generator.worldgen(spec.seed, spec.noise_settings, spec.facts)

          Valimc.Native.worldgen_biome_locate(state, spec.biome_source, names, pos)
        end

        case Valimc.Worldgen.Pool.run(search, 50_000) do
          {:ok, {:ok, found}} -> {:ok, found}
          {:ok, other} -> {:error, other}
          {:error, reason} -> {:error, reason}
        end

      {:ok, %{kind: :flat, biome: id}} ->
        biome = Valimc.Protocol.Data.registry_name("minecraft:worldgen/biome", id)
        {:ok, everywhere(dimension, biome, names, pos)}

      nil ->
        {:ok, everywhere(dimension, "minecraft:plains", names, pos)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp everywhere(dimension, biome, names, {x, y, z}) do
    {min_y, height} = Valimc.World.Dimension.bounds(dimension)
    if biome in names, do: {x, y |> max(min_y + 1) |> min(min_y + height), z, biome}
  end
end
