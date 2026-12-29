defmodule Valimc.Worldgen.StructureFile do
  @moduledoc """
  A structure template (`StructureTemplate`, VMC-054c): what a structure block
  saves and loads, as the compound of its file and as the generator takes it.

  A template is `%{size, palettes, entities}`: each palette the template's blocks
  `{position, state, nbt | nil}`, positions from its corner, in the order vanilla
  places them; each entity `{position, block, fields}`.
  """
  alias Valimc.Data.{BlockFacts, Blocks, BlockStateTag, NBT}
  alias Valimc.Storage.DataFix
  alias Valimc.Text.Snbt

  # Blocks whose shape is asked in the world (`Block.hasDynamicShape`), which a
  # template never lists as full ones; shulker boxes and pistons have data anyway.
  @dynamic MapSet.new(
             ~w(moving_piston bamboo scaffolding powder_snow pointed_dripstone sulfur_spike
                icicle firefly_bush),
             &Blocks.id/1
           )
  @air Blocks.default_state("air")
  # The most cells a file's size may span: far beyond what a structure block saves.
  @cells 16_777_216

  @doc "A template of `size` with `blocks` (one palette, any order) and `entities`."
  def new(size, blocks, entities),
    do: %{size: size, palettes: [order(blocks)], entities: entities}

  @doc "What `getOrCreate` makes of a name nobody saved."
  def empty, do: %{size: {0, 0, 0}, palettes: [], entities: []}

  @doc "Full blocks, then others, then those with data, each by height, x and z (`buildInfoList`)."
  def order(blocks) do
    Enum.sort_by(blocks, fn {{x, y, z}, state, nbt} -> {class(state, nbt), y, x, z} end)
  end

  defp class(_state, nbt) when nbt != nil, do: 2
  defp class(state, nil), do: if(full?(state), do: 0, else: 1)

  @doc "Whether a template lists `state` among its full blocks."
  def full?(state),
    do:
      BlockFacts.flag?(state, :full_collision) and
        not MapSet.member?(@dynamic, Blocks.block_id(state))

  # ---- The file ----

  @doc "The compound of a template's file (`save`)."
  def write(template) do
    {palettes, blocks} = write_blocks(template.palettes)

    palette =
      case palettes do
        [one] -> %{"palette" => one}
        many -> %{"palettes" => NBT.list(many)}
      end

    entities =
      for {position, block, fields} <- template.entities do
        {:compound,
         %{
           "pos" => doubles(position),
           "blockPos" => ints(block),
           "nbt" => {:compound, fields}
         }}
      end

    {:compound,
     Map.merge(palette, %{
       "blocks" => NBT.list(blocks),
       "entities" => NBT.list(entities),
       "size" => ints(template.size),
       "DataVersion" => {:int, Valimc.Data.Version.data_version()}
     })}
  end

  defp write_blocks([]), do: {[NBT.list([])], []}

  # States are numbered in the order the first palette meets them; the others say
  # which state each number is for them.
  defp write_blocks([first | rest]) do
    ids =
      Enum.reduce(first, %{}, fn {_, state, _}, ids ->
        if is_map_key(ids, state), do: ids, else: Map.put(ids, state, map_size(ids))
      end)

    blocks =
      for {position, state, nbt} <- first do
        fields = %{"pos" => ints(position), "state" => {:int, ids[state]}}
        {:compound, if(nbt, do: Map.put(fields, "nbt", nbt), else: fields)}
      end

    others =
      for palette <- rest do
        first
        |> Enum.zip(palette)
        |> Map.new(fn {{_, state, _}, {_, other, _}} -> {ids[state], other} end)
        |> listed()
      end

    {[listed(Map.new(ids, fn {state, id} -> {id, state} end)) | others], blocks}
  end

  defp listed(states),
    do: states |> Enum.sort() |> Enum.map(fn {_, state} -> state_tag(state) end) |> NBT.list()

  defp state_tag(state) do
    id = %{"id" => {:string, "minecraft:" <> Blocks.name(Blocks.block_id(state))}}

    case Blocks.properties(state) do
      [] ->
        {:compound, id}

      properties ->
        properties = for {key, value} <- properties, into: %{}, do: {key, {:string, value}}
        {:compound, Map.put(id, "properties", {:compound, properties})}
    end
  end

  defp ints({x, y, z}), do: {:list, {:int, [x, y, z]}}

  defp doubles({x, y, z}),
    do: NBT.list([NBT.double(x * 1.0), NBT.double(y * 1.0), NBT.double(z * 1.0)])

  @doc """
  The template of a file's compound (`load`): `{:ok, template}`, or an error for
  one of a version ValiMC does not upgrade or of a size no file should have.
  """
  def read({:compound, _} = root) do
    with {:ok, {:compound, fields}} <- DataFix.upgrade(:structure, root),
         size = triple(fields["size"], &integer/1, 0),
         :ok <- sized(size) do
      blocks = compounds(fields["blocks"])

      palettes =
        case fields["palettes"] do
          {:list, _} = palettes -> NBT.items(palettes)
          _ -> [fields["palette"]]
        end

      entities =
        for entity <- compounds(fields["entities"]),
            {:compound, nbt} <- [entity["nbt"]],
            do: {triple(entity["pos"], &NBT.to_double/1, 0.0), position(entity["blockPos"]), nbt}

      {:ok,
       %{
         size: size,
         palettes: Enum.map(palettes, &read_palette(&1, blocks, size)),
         entities: entities
       }}
    end
  end

  def read(_), do: {:error, :invalid_structure}

  defp sized({x, y, z}) do
    if Enum.all?([x, y, z], &(&1 in 0..@cells)) and x * y * z <= @cells,
      do: :ok,
      else: {:error, :structure_too_large}
  end

  defp read_palette(palette, blocks, {width, height, depth}) do
    states = palette |> compounds() |> Enum.map(&state/1) |> List.to_tuple()

    blocks =
      for block <- blocks,
          {x, y, z} = at = position(block["pos"]),
          x in 0..(width - 1)//1 and y in 0..(height - 1)//1 and z in 0..(depth - 1)//1,
          into: %{} do
        index = integer(block["state"]) || 0
        state = if index in 0..(tuple_size(states) - 1)//1, do: elem(states, index), else: @air
        nbt = with {:compound, _} = nbt <- block["nbt"], do: nbt, else: (_ -> nil)
        {at, {state, nbt}}
      end

    order(for {at, {state, nbt}} <- blocks, do: {at, state, nbt})
  end

  defp state(fields) do
    case BlockStateTag.read({:compound, fields}) do
      {:ok, state} -> state
      :error -> @air
    end
  end

  defp compounds({:list, _} = list), do: for({:compound, fields} <- NBT.items(list), do: fields)
  defp compounds(_), do: []

  defp position(tag), do: triple(tag, &integer/1, 0)

  defp triple({:list, _} = list, read, default) do
    values = Enum.map(NBT.items(list), &(read.(&1) || default))
    at = fn index -> Enum.at(values, index, default) end
    {at.(0), at.(1), at.(2)}
  end

  defp triple(_, _read, default), do: {default, default, default}

  defp integer(nil), do: nil
  defp integer(tag), do: NBT.to_integer(tag, 32)

  # ---- For the generator ----

  @doc """
  The template as an entry of `structure_templates.json`, which
  `Native.worldgen_own_template/1` reads: runs of states over its volume, the
  data of its blocks as text and its jigsaw blocks.
  """
  def entry(%{size: {x, y, z}} = template) do
    %{
      "size" => [x, y, z],
      "palettes" => length(template.palettes),
      "blocks" => Enum.map(template.palettes, &volume(&1, template.size)),
      "jigsaws" => Enum.map(template.palettes, &jigsaws/1),
      "entities" =>
        for {{x, y, z}, {bx, by, bz}, %{"id" => {:string, _}} = fields} <- template.entities do
          [x * 1.0, y * 1.0, z * 1.0, bx, by, bz, Snbt.to_string({:compound, fields})]
        end
    }
  end

  defp volume(blocks, {width, height, depth}) do
    cells =
      blocks
      |> Enum.map(fn {{x, y, z}, state, _} -> {(y * width + x) * depth + z, state} end)
      |> Enum.sort()

    states = blocks |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    numbers = states |> Enum.with_index(1) |> Map.new()

    {runs, next} =
      Enum.reduce(cells, {[], 0}, fn {cell, state}, {runs, next} ->
        number = numbers[state]
        runs = if cell > next, do: [{0, cell - next} | runs], else: runs

        case runs do
          [{^number, count} | rest] -> {[{number, count + 1} | rest], cell + 1}
          _ -> {[{number, 1} | runs], cell + 1}
        end
      end)

    left = width * height * depth - next
    runs = if left > 0, do: [{0, left} | runs], else: runs

    %{
      "states" => for(state <- states, do: [state, if(full?(state), do: 1, else: 0)]),
      "volume" => runs |> Enum.reverse() |> Enum.flat_map(fn {n, count} -> [n, count] end),
      "nbt" => for({{x, y, z}, _, nbt} <- blocks, nbt != nil, do: [x, y, z, Snbt.to_string(nbt)])
    }
  end

  defp jigsaws(blocks) do
    for {{x, y, z}, state, {:compound, _} = nbt} <- blocks,
        Valimc.Blocks.Jigsaw.jigsaw?(state) do
      jigsaw = Valimc.Blocks.Jigsaw.read(nbt, state)

      [x, y, z, Valimc.Blocks.Jigsaw.orientation(state), jigsaw.joint] ++
        [jigsaw.name, jigsaw.pool, jigsaw.target] ++
        [jigsaw.placement_priority, jigsaw.selection_priority]
    end
  end
end
