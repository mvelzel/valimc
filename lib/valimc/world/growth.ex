defmodule Valimc.World.Growth do
  @moduledoc """
  Plants that grow in a group (VMC-039a, VMC-039b, VMC-039c): crops,
  pumpkin and melon stems, sugar cane, cactus, farmland, saplings and
  mangrove propagules, grass blocks, mycelium and nylium, torchflowers,
  pitcher crops, nether wart, cocoa, sweet berries, kelp, the vines and
  bamboo. Snow and ice, which melt beside light (VMC-039d), tick with them,
  and so do the blocks `valimc_core::rules::wild` and `dripstone` run
  (VMC-031d): leaves, mushrooms, vines, chorus flowers, eyeblossoms,
  speleothems and copper that weathers (its chests are block entities, which
  their owner ages).

  Their random ticks and bone meal run in the block rules
  (`valimc_core::rules::growth` and `plants`); what those hand the generator
  (trees, what bone meal places on a grass block, nylium, moss, a mushroom
  or a fungus)
  grows here in a task. This module also says which states the native
  sampler hands the rules (the randomly ticking states of those blocks, from
  `priv/physics/random_ticking.json`).
  """
  use Valimc.Data.Facts, "physics/random_ticking.json"
  use Valimc.Data.Facts, file: "physics/growth.json", as: :growth_facts
  use Valimc.Data.Tags

  alias Valimc.Data.Grid
  alias Valimc.World.{BoxEdit, Region, View}
  import Bitwise, only: [<<<: 2]

  @blocks MapSet.new(
            ~w(wheat carrots potatoes beetroots pumpkin_stem melon_stem sugar_cane cactus farmland
               grass_block mycelium crimson_nylium warped_nylium torchflower_crop pitcher_crop
               nether_wart cocoa sweet_berry_bush kelp weeping_vines twisting_vines cave_vines
               bamboo_sapling bamboo snow ice
               brown_mushroom red_mushroom vine chorus_flower open_eyeblossom closed_eyeblossom
               potted_open_eyeblossom potted_closed_eyeblossom pointed_dripstone sulfur_spike
               icicle) ++
              Map.keys(@growth_facts["saplings"]) ++
              for([name | _] <- @facts["runs"], String.ends_with?(name, "_leaves"), do: name) ++
              for(
                [name | _] <- @facts["runs"],
                String.contains?(name, "copper") or String.contains?(name, "lightning_rod"),
                not String.ends_with?(name, "copper_chest"),
                do: name
              )
          )

  @states for [name, first, last] <- @facts["runs"],
              MapSet.member?(@blocks, name),
              state <- first..last,
              do: state

  @ticking for [_, first, last] <- @facts["runs"], state <- first..last, do: state

  @doc "The randomly ticking states of the blocks the rules tick, besides lava."
  def states, do: @states

  @doc "Every randomly ticking state (`BlockState.isRandomlyTicking`)."
  def ticking_states, do: @ticking

  @doc """
  Grow what the generator grows for the actions whose result asks for it
  (`outcome` of a rules run with `actions`), each in a task (`start/2`).
  """
  def grow(_dimension, _actions, nil), do: :ok

  def grow(dimension, actions, %{results: results}) do
    for {action, 2} <- Enum.zip(actions, results), do: start(dimension, elem(action, 1))
    :ok
  end

  @doc "Grow what the generator grows at `position` in a task (`generate/2`)."
  def start(dimension, position) do
    Task.Supervisor.start_child(
      Valimc.TransferWorkers,
      Valimc.World.Dimension.bind(fn -> generate(dimension, position) end)
    )
  catch
    :exit, _ -> :busy
  end

  @doc """
  Grow what the generator grows at `position` in `dimension`
  (synchronously): a sapling's or azalea's tree, or what bone meal places on
  a grass block, nylium, moss, a mushroom (VMC-039b) or a fungus (its huge
  fungus, VMC-039c), with the generator's
  own random; `:ok`, or `{:error, reason}` with nothing changed.
  """
  def generate(dimension, {x, _, z} = position) do
    {cx, cz} = Grid.chunk_key(x, z)
    chunks = for dz <- -1..1, dx <- -1..1, do: {cx + dx, cz + dz}
    seed = :rand.uniform(1 <<< 62)

    with {:ok, {worldgen, source}} <- generator(dimension),
         {:ok, images} <- images(dimension, chunks),
         input = for({cx, cz} = c <- chunks, do: {cx, cz, Map.fetch!(images, c)}),
         {:ok, {:ok, {blocks, entities}}} <-
           Valimc.Worldgen.Pool.run(
             fn ->
               Valimc.Native.worldgen_grow(
                 worldgen,
                 source,
                 Valimc.World.BlockRules.native(),
                 position,
                 input,
                 base(),
                 seed
               )
             end,
             10_000
           ),
         {:ok, entries} <- Valimc.Worldgen.FullChunk.block_entities(entities, %{}) do
      commit(dimension, blocks, entries)
    else
      {:ok, {:ok, nil}} -> {:error, :nothing_grew}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  # One box edit over every region the growth touches, fenced on the states
  # it replaced, with its block entities (a beehive's bees); the owners run
  # the shape updates its cells cause.
  defp commit(dimension, blocks, entries) do
    edits = for {position, _, new} <- blocks, into: %{}, do: {position, new}
    expected = for {position, old, _} <- blocks, into: %{}, do: {position, old}
    entries = BoxEdit.by_region(entries)
    expected = BoxEdit.by_region(expected)

    parts =
      Map.new(BoxEdit.by_region(edits), fn {key, edits} ->
        {key,
         %{
           edits: edits,
           expected: Map.get(expected, key, %{}),
           entries: Map.get(entries, key, %{})
         }}
      end)

    BoxEdit.commit(dimension, parts)
  end

  # The dimension's generator: its noise generation, or the plains' features
  # for a flat world.
  defp generator(dimension) do
    run = fn fun ->
      case Valimc.Worldgen.Pool.run(fun, 50_000) do
        {:ok, {:ok, state}} -> {:ok, state}
        {:ok, error} -> error
        error -> error
      end
    end

    case Valimc.World.Spec.generation(Valimc.World.Spec.current(), dimension) do
      {:ok, %{kind: :noise} = spec} ->
        with {:ok, state} <-
               run.(fn ->
                 Valimc.Worldgen.Generator.worldgen(spec.seed, spec.noise_settings, spec.facts)
               end),
             do: {:ok, {state, spec.biome_source}}

      _flat ->
        with {:ok, state} <- run.(fn -> Valimc.Worldgen.Generator.worldgen(0) end),
             do: {:ok, {state, "fixed:minecraft:plains"}}
    end
  end

  # Column images by chunk, from the running owners.
  defp images(dimension, chunks) do
    chunks
    |> Enum.group_by(&Grid.region_key/1)
    |> Enum.reduce_while({:ok, %{}}, fn {key, group}, {:ok, images} ->
      with {:ok, owner} <- Valimc.World.existing_owner(Grid.section(dimension, key, :section)),
           {:ok, %{images: read}} <- Region.column_images(owner, group) do
        {:cont, {:ok, Map.merge(images, read)}}
      else
        _ -> {:halt, {:error, :unloaded}}
      end
    end)
  end

  defp base, do: for(y <- Grid.min_y()..Grid.max_y(), do: Valimc.World.Chunk.base(y))

  tagged(corals(tags), do: ids(tags, "worldgen/biome", "produces_corals_from_bonemeal"))

  @doc """
  Whether bone meal on the water at `position` in `dimension` grows corals
  (`BiomeTags.PRODUCES_CORALS_FROM_BONEMEAL` at that cell; vanilla asks at
  each cell it tries).
  """
  def corals?(dimension, position) do
    case View.biome(View.new(dimension), position) do
      {:ok, biome} -> biome in corals()
      :error -> false
    end
  end
end
