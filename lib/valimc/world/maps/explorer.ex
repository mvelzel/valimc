defmodule Valimc.World.Maps.Explorer do
  @moduledoc """
  Explorer maps (VMC-051d4, `ExplorationMapFunction`): what they lead to, and
  the map behind one a loot table or a trade made.

  A table asks for a structure and is drawn again once `find/5` found it, in a
  job of the group that draws it. This owner keeps the starts that maps lead to
  already (vanilla's references of a structure start), so that the next map
  leads elsewhere, in a file of its own beside the maps. `chart/2` then makes
  the map; its outline of land and water, thousands of biomes from the
  generator, is drawn by a task, one map at a time, and is on the map a moment
  later.
  """
  use GenServer
  use Valimc.Data.Tags
  import Bitwise
  alias Valimc.Blocks.Loot
  alias Valimc.Data.NBT
  alias Valimc.Protocol.{Data, ItemStack}
  alias Valimc.World.{DelayedWrite, Dimension, Maps, Spec}
  alias Valimc.World.Maps.{MapData, MapFiles}
  alias Valimc.Worldgen.{Generator, Locate, Pool}

  @id "minecraft:map_id"
  @marks "minecraft:map_decorations"
  tagged(water(tags),
    do:
      Enum.map(
        ids(tags, "worldgen/biome", "water_on_map_outlines"),
        &Data.registry_name("minecraft:worldgen/biome", &1)
      )
  )

  # The id of a map a table made is this less its scale, until it is charted.
  @uncharted 2_147_483_647
  # Outlines that may wait; a map without one is drawn as it is explored.
  @most 256

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The structure of `tag` that a map made at `origin` leads to
  (`findNearestMapStructure`): `{:ok, {x, y, z}}`, `{:ok, nil}` or an error.
  With `skip` one that no other map leads to, which is then taken. It searches
  for up to seconds: for a job.
  """
  def find(dimension, tag, {x, y, z}, radius, skip) do
    known = if skip, do: GenServer.call(__MODULE__, {:known, dimension}, :infinity)
    origin = {floor(x), floor(y), floor(z)}

    case Locate.nearest(dimension, Loot.structure_tag(tag), origin, min(radius, 100), known) do
      {:ok, {x, y, z, id}} ->
        # Another search may have taken it meanwhile.
        if not skip or take(dimension, {id, {x >>> 4, z >>> 4}}),
          do: {:ok, {x, y, z}},
          else: find(dimension, tag, origin, radius, skip)

      other ->
        other
    end
  end

  defp take(dimension, start),
    do: GenServer.call(__MODULE__, {:take, dimension, start}, :infinity)

  @doc """
  `stacks` (a list or a tuple, nil for none) as a table without map ids gave
  them, each explorer map with a map of its own in `dimension`
  (`MapItem.applyNewSavedData`).
  """
  def chart(stacks, dimension) when is_tuple(stacks),
    do: stacks |> Tuple.to_list() |> chart(dimension) |> List.to_tuple()

  def chart(stacks, dimension) when is_list(stacks),
    do: Enum.map(stacks, &charted(&1, dimension))

  defp charted(%ItemStack{components: %{@id => scale, @marks => marks}} = stack, dimension)
       when scale >= @uncharted - 4 do
    {_, _, x, z, _} = List.keyfind(marks, "+", 0)
    opts = [unlimited: true]
    map = MapData.fresh(Dimension.name(dimension), floor(x), floor(z), @uncharted - scale, opts)
    id = Maps.create(map)
    GenServer.cast(__MODULE__, {:outline, id, dimension, {map.x, map.z}, 1 <<< map.scale})
    %{stack | components: Map.put(stack.components, @id, id)}
  end

  defp charted(stack, _dimension), do: stack

  @doc """
  The colours of a map around `centre`, `scale` blocks a pixel, with the
  outline of the land and water there (`MapItem.renderBiomePreviewMap`), or nil
  in a world without a generator.
  """
  def outline(dimension, centre, scale) do
    with {:ok, %{kind: :noise} = spec} <- Spec.generation(Spec.current(), dimension) do
      draw = fn ->
        {:ok, state} = Generator.worldgen(spec.seed, spec.noise_settings, spec.facts)
        render(state, spec.biome_source, centre, scale, Dimension.sea_level(dimension))
      end

      with {:ok, {:ok, colours}} <- Pool.run(draw, 50_000), do: colours, else: (_ -> nil)
    else
      _ -> nil
    end
  end

  @doc "The outline the generator `state` gives, on a dirty scheduler."
  def render(state, biome_source, centre, scale, y),
    do: Valimc.Native.worldgen_map_outline(state, biome_source, centre, scale, y, water())

  ## The owner

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = opts[:dir] && Path.join(opts[:dir], "targets.dat")

    {:ok,
     %{
       path: path,
       known: read(path),
       writes: DelayedWrite.new(path && fn _ -> :ok end),
       waiting: :queue.new(),
       drawing: nil
     }}
  end

  @impl true
  def handle_call({:known, dimension}, _from, state),
    do: {:reply, state.known |> Map.get(dimension, MapSet.new()) |> MapSet.to_list(), state}

  def handle_call({:take, dimension, start}, _from, state) do
    known = Map.get(state.known, dimension, MapSet.new())

    if MapSet.member?(known, start) do
      {:reply, false, state}
    else
      state = %{state | known: Map.put(state.known, dimension, MapSet.put(known, start))}
      {:reply, true, %{state | writes: DelayedWrite.changed(writes(state), [:targets])}}
    end
  end

  @impl true
  def handle_cast({:outline, _, _, _, _} = outline, state) do
    if :queue.len(state.waiting) < @most,
      do: {:noreply, draw(%{state | waiting: :queue.in(outline, state.waiting)})},
      else: {:noreply, state}
  end

  @impl true
  def handle_info({ref, _}, %{drawing: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, draw(%{state | drawing: nil})}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{drawing: ref} = state),
    do: {:noreply, draw(%{state | drawing: nil})}

  def handle_info(message, state),
    do: {:noreply, %{state | writes: DelayedWrite.handle(writes(state), message)}}

  @impl true
  def terminate(_reason, state), do: DelayedWrite.flush(writes(state))

  defp draw(%{drawing: nil} = state) do
    case :queue.out(state.waiting) do
      {{:value, {:outline, id, dimension, centre, scale}}, waiting} ->
        task =
          Task.Supervisor.async_nolink(Valimc.TransferWorkers, fn ->
            with colours when colours != nil <- outline(dimension, centre, scale),
                 do: Maps.paint(id, colours)
          end)

        %{state | waiting: waiting, drawing: task.ref}

      {:empty, _} ->
        state
    end
  end

  defp draw(state), do: state

  ## Its file

  defp writes(%{path: nil, writes: writes}), do: writes

  defp writes(%{path: path, known: known, writes: writes}),
    do: %{writes | write: fn _ -> MapFiles.write_data(path, to_tag(known)) end}

  defp read(nil), do: %{}

  defp read(path) do
    case MapFiles.read_data(path) do
      {:ok, {:compound, dimensions}} ->
        for {name, starts} <- dimensions,
            {:ok, dimension} <- [Dimension.parse(name)],
            into: %{} do
          {dimension,
           for {:compound,
                %{"id" => {:string, id}, "chunk" => {:int_array, <<x::signed-32, z::signed-32>>}}} <-
                 NBT.items(starts),
               into: MapSet.new() do
             {id, {x, z}}
           end}
        end

      _ ->
        %{}
    end
  end

  defp to_tag(known) do
    {:compound,
     for {dimension, starts} <- known, into: %{} do
       {Dimension.name(dimension),
        NBT.list(
          for {id, {x, z}} <- Enum.sort(starts) do
            {:compound,
             %{"id" => {:string, id}, "chunk" => {:int_array, <<x::signed-32, z::signed-32>>}}}
          end
        )}
     end}
  end
end
